import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// L2 财务状态补全：净值 / 流动性 / 负债 / 储蓄 / 健康度（全部 Ledger 派生、确定性）。
final class BalanceSheetTests: XCTestCase {
    private let cny = CurrencyCode.cny

    private func account(_ name: String, _ type: AccountType, opening: Int64) -> Account {
        Account(name: name, type: type, currency: .cny, initialBalanceMinor: opening)
    }

    // MARK: 净值与负债

    func testNetWorthTreatsCreditCardAsLiability() {
        let cash = account("现金", .cash, opening: 1_000_000)      // ¥10,000
        let card = account("信用卡", .creditCard, opening: 0)
        let sheet = BalanceSheetEngine.sheet(
            accounts: [cash, card],
            balances: [cash.id: SignedAmount(minorUnits: 1_000_000, currency: cny),
                       card.id: SignedAmount(minorUnits: -300_000, currency: cny)],  // 欠 ¥3,000
            monthlyAverageExpenseMinor: 300_000,   // ¥3,000 / 月
            bufferMinor: nil
        )
        XCTAssertEqual(sheet.totalAssetsMinor, 1_000_000)
        XCTAssertEqual(sheet.totalLiabilitiesMinor, 300_000)
        XCTAssertEqual(sheet.netWorthMinor, 700_000, "净值 = 资产 − 负债")
        XCTAssertEqual(sheet.liabilities.count, 1)
        XCTAssertEqual(sheet.liabilities.first?.type, .creditCard)
        XCTAssertEqual(sheet.debtRatioPercent ?? 0, 30, accuracy: 0.01)
        XCTAssertEqual(sheet.liquidAssetsMinor, 1_000_000, "信用卡不计入流动性资产")
    }

    func testNegativeNetWorthIsAtRisk() {
        let cash = account("现金", .cash, opening: 100_000)
        let card = account("信用卡", .creditCard, opening: 0)
        let sheet = BalanceSheetEngine.sheet(
            accounts: [cash, card],
            balances: [cash.id: SignedAmount(minorUnits: 100_000, currency: cny),
                       card.id: SignedAmount(minorUnits: -500_000, currency: cny)],
            monthlyAverageExpenseMinor: nil, bufferMinor: nil
        )
        XCTAssertEqual(sheet.netWorthMinor, -400_000)
        XCTAssertEqual(sheet.health.level, .atRisk)
        XCTAssertTrue(sheet.health.reasons.contains { $0.contains("净资产为负") })
    }

    // MARK: 流动性与健康度

    func testLiquidityDaysDrivesHealthLevel() {
        let cash = account("现金", .cash, opening: 1_000_000)
        // ¥3,000/月 → ¥100/天 → ¥10,000 覆盖 100 天
        let moderate = BalanceSheetEngine.sheet(
            accounts: [cash], balances: [cash.id: SignedAmount(minorUnits: 1_000_000, currency: cny)],
            monthlyAverageExpenseMinor: 300_000, bufferMinor: nil
        )
        XCTAssertEqual(moderate.liquidityDays, 100)
        XCTAssertEqual(moderate.health.level, .healthy)

        // ¥1,000/月 → ¥33.33/天 → 300 天覆盖
        let strong = BalanceSheetEngine.sheet(
            accounts: [cash], balances: [cash.id: SignedAmount(minorUnits: 1_000_000, currency: cny)],
            monthlyAverageExpenseMinor: 100_000, bufferMinor: nil
        )
        XCTAssertEqual(strong.health.level, .strong)
    }

    func testBufferBreachDowngradesHealth() {
        let cash = account("现金", .cash, opening: 1_000_000)
        let sheet = BalanceSheetEngine.sheet(
            accounts: [cash], balances: [cash.id: SignedAmount(minorUnits: 1_000_000, currency: cny)],
            monthlyAverageExpenseMinor: 100_000, bufferMinor: 2_000_000   // 底线高于现有资产
        )
        XCTAssertEqual(sheet.health.level, .attention)
        XCTAssertTrue(sheet.health.reasons.contains { $0.contains("低于安全底线") })
    }

    func testNonCNYAccountExcludedFromNetWorthButVisibleInForeignLines() {
        let cnyAccount = account("现金", .cash, opening: 500_000)
        let jpy = Account(name: "日元", type: .bank, currency: .jpy, initialBalanceMinor: 10_000_000)
        let usd = Account(name: "美元", type: .bank, currency: .usd, initialBalanceMinor: 50_000_00)
        let sheet = BalanceSheetEngine.sheet(
            accounts: [cnyAccount, jpy, usd], balances: [:],
            monthlyAverageExpenseMinor: nil, bufferMinor: nil
        )
        XCTAssertEqual(sheet.totalAssetsMinor, 500_000, "外币账户不并入人民币净值")
        XCTAssertEqual(sheet.foreignLines.count, 2, "外币账户按币种分组")
        XCTAssertEqual(sheet.foreignLines[.jpy]?.count, 1)
        XCTAssertEqual(sheet.foreignLines[.usd]?.count, 1)
        XCTAssertEqual(sheet.foreignLines[.jpy]?.first?.balanceMinor, 10_000_000, "保留原币余额")
        XCTAssertEqual(sheet.foreignLines[.usd]?.first?.balanceMinor, 50_000_00)
    }

    // MARK: 储蓄

    func testSavingsRate() {
        let reference = Date()
        let tx = { (type: TransactionType, yuan: Int64) in
            Transaction(accountID: AccountID(), type: type,
                        amount: Money(unchecked: yuan * 100, currency: self.cny),
                        occurredAt: reference.addingTimeInterval(-86_400), source: .manual)
        }
        let period = DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference)
        let summary = SavingsEngine.summary(
            transactions: [tx(.income, 30_000), tx(.expense, 18_000)],
            period: period, currency: cny
        )
        XCTAssertEqual(summary.incomeMinor, 3_000_000)
        XCTAssertEqual(summary.expenseMinor, 1_800_000)
        XCTAssertEqual(summary.savedMinor, 1_200_000)
        XCTAssertEqual(summary.ratePercent ?? 0, 40, accuracy: 0.01)
        XCTAssertEqual(summary.observedDays, 30)
    }

    func testSavingsWithoutIncomeHasNoRate() {
        let reference = Date()
        let period = DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference)
        let expense = Transaction(accountID: AccountID(), type: .expense,
                                  amount: Money(unchecked: 50_000, currency: cny),
                                  occurredAt: reference.addingTimeInterval(-86_400), source: .manual)
        let summary = SavingsEngine.summary(transactions: [expense], period: period, currency: cny)
        XCTAssertNil(summary.ratePercent, "无收入时不给储蓄率，而不是算成 -∞")
        XCTAssertEqual(summary.savedMinor, -50_000)
    }
}
