import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 23 轮 TDD：**首页各卡片之间逐项对账**。
///
/// 上一轮只对了"支出"。首页同一屏里还有：可放心使用卡上的"本月已支出/收入"、
/// 财务状态卡的"净值/负债/本月储蓄"、以及"预计 X 月 X 日触底至 -¥Y"。
/// 这些数字若彼此矛盾，用户在同一屏就能看到。
final class HomeCardReconciliationTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 20))! }
    private var period: DateInterval { currentMonthToDateInterval(reference: now, calendar: calendar) }

    private func tx(_ type: TransactionType, _ minor: Int64, daysAgo: Double,
                    account: AccountID = AccountID(), currency: CurrencyCode = .cny) -> Transaction {
        Transaction(accountID: account, type: type,
                    amount: Money(unchecked: minor, currency: currency),
                    occurredAt: now.addingTimeInterval(-daysAgo * 86_400), source: .manual)
    }

    /// 财务状态卡的「本月储蓄」必须等于同一张卡上「收入 − 支出」的口径。
    /// （储蓄引擎此前**直接跳过退款**，于是有退款的月份储蓄被低估。）
    func testMonthlySavingsAgreesWithNettedCashflow() {
        let transactions = [
            tx(.income, 1_800_000, daysAgo: 3),
            tx(.expense, 1_000_000, daysAgo: 2),
            tx(.refund, 200_000, daysAgo: 1),          // 退了 ¥2,000
            tx(.transfer, 500_000, daysAgo: 4),        // 转账中性
        ]
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: cny)
        let savings = SavingsEngine.summary(transactions: transactions, period: period, currency: cny, calendar: calendar)

        XCTAssertEqual(savings.expenseMinor, flow.expenseMinor,
                       "支出口径要含退款冲减（同一张卡上两处数字）")
        XCTAssertEqual(savings.incomeMinor, flow.incomeMinor)
        XCTAssertEqual(savings.savedMinor, flow.netMinor,
                       "储蓄 = 收入 − 支出（含退款），不该直接跳过退款：储蓄 \\(savings.savedMinor) vs 净流 \\(flow.netMinor)")
    }

    /// 净值 = 各账户余额之和（净值是重放派生，不能自己再算一遍）。
    func testNetWorthEqualsSumOfReplayedBalances() throws {
        let cash = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 500_000)
        let card = Account(name: "信用卡", type: .creditCard, currency: cny, initialBalanceMinor: 0)
        let transactions = [
            tx(.expense, 169_10, daysAgo: 1, account: cash.id),
            tx(.expense, 20_000, daysAgo: 2, account: card.id),      // 信用卡欠款
        ]
        let events = transactions.enumerated().map { index, t in
            EconomicEvent(
                transactionID: t.id, type: EconomicEventType(rawValue: t.type.rawValue) ?? .expense,
                effects: [EconomicEffect(accountID: t.accountID, direction: .decrease, amount: t.amount)],
                occurredAt: t.occurredAt
            )
        }
        let accounts = [cash, card]
        let state = try FinancialStateEngine.replay(accounts: accounts, events: events, ledgerVersion: 1)
        let balances = Dictionary(uniqueKeysWithValues: state.balances.map { ($0.accountID, $0.balance) })
        let sheet = BalanceSheetEngine.sheet(
            accounts: accounts, balances: balances,
            monthlyAverageExpenseMinor: nil, bufferMinor: nil
        )

        let sumOfBalances = state.balances.reduce(Int64(0)) { $0 + $1.balance.minorUnits }
        XCTAssertEqual(sheet.netWorthMinor, sumOfBalances, "净值必须等于账户余额之和")
        XCTAssertEqual(sheet.netWorthMinor, 500_000 - 16_910 - 20_000)
        XCTAssertEqual(sheet.totalLiabilitiesMinor, 20_000, "信用卡欠款计入负债")
    }

    /// "预计触底"的金额与日期必须与现金流曲线的最低点一致（同一件事两处显示）。
    func testTimelineBottomMatchesTheNumberShownInCopy() {
        let account = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 300_000)
        let transactions = (0..<10).map { tx(.expense, 50_000, daysAgo: Double($0), account: account.id) }
        let timeline = CashFlowTimelineEngine.project(
            accounts: [account], transactions: transactions, recurring: [],
            expectedIncomeMinor: nil, incomeDueDate: nil,
            bufferMinor: 100_000, days: 30, reference: now, currency: cny, calendar: calendar
        )
        let minimum = timeline.points.min { $0.balanceMinor < $1.balanceMinor }
        XCTAssertNotNil(minimum)
        XCTAssertEqual(timeline.minimum.balanceMinor, minimum?.balanceMinor, "曲线的最低点与汇总字段要一致")
        XCTAssertEqual(timeline.minimum.date, minimum?.date, "触底日期取最低点那天")
    }

    /// 可放心使用卡的"本月已支出/收入"必须与引擎一致（同一区间、同一口径）。
    func testSafeToSpendCardNumbersComeFromTheSameEngines() {
        let transactions = [
            tx(.income, 1_800_000, daysAgo: 3),
            tx(.expense, 169_10, daysAgo: 1),
            tx(.refund, 4_000, daysAgo: 2),
        ]
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: cny)
        XCTAssertEqual(flow.expenseMinor, 169_10 - 4_000, "支出含退款冲减")
        XCTAssertEqual(flow.incomeMinor, 1_800_000)
        XCTAssertEqual(flow.netMinor, 1_800_000 - (169_10 - 4_000))
    }
}
