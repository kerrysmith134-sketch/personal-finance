import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 多币种统计折算（U3）：外币交易按写入时快照汇率折算进本位币消费报表。
///
/// 用户反馈："我需要在国外消费"——记一笔日元后，此前它从所有消费报表里消失
/// （被 `t.amount.currency == currency` 整体排除）。修法是 `settledMinor(for:base:)`：
/// 同币种原额；外币用写入时快照的 `effectAmountMinor`；无快照（旧库）→ nil（排除）。
final class MultiCurrencyStatsTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// 构造一笔"已快照 fx"的外币交易（模拟 confirm 后落库的形态）。
    private func fxExpense(
        _ amountMinor: Int64, _ currency: CurrencyCode,
        effectMinor: Int64, effectCurrency: CurrencyCode,
        daysAgo: Int, category: CategoryID? = nil
    ) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: amountMinor, currency: currency),
            occurredAt: now.addingTimeInterval(-Double(daysAgo) * 86_400),
            categoryID: category,
            source: .text,
            fxRate: 5.0,
            effectAmountMinor: effectMinor,
            effectCurrency: effectCurrency
        )
    }

    private func cnyExpense(_ minor: Int64, daysAgo: Int, category: CategoryID? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: now.addingTimeInterval(-Double(daysAgo) * 86_400),
            categoryID: category,
            source: .text
        )
    }

    private func period(days: Int) -> DateInterval {
        DateInterval(start: now.addingTimeInterval(-Double(days) * 86_400), end: now)
    }

    // MARK: ① settledMinor 基本口径

    func testSettledMinorSameCurrencyReturnsOriginal() {
        let t = cnyExpense(50_000, daysAgo: 1)
        XCTAssertEqual(settledMinor(for: t, base: .cny), 50_000)
    }

    func testSettledMinorForeignWithSnapshotReturnsEffect() {
        // 12,000 JPY × 5 = 60,000 CNY minor（写入时快照的效应金额）
        let t = fxExpense(12_000, .jpy, effectMinor: 60_000, effectCurrency: .cny, daysAgo: 1)
        XCTAssertEqual(settledMinor(for: t, base: .cny), 60_000)
    }

    func testSettledMinorForeignWithoutSnapshotReturnsNil() {
        // 旧库外币行无快照 → nil（排除，不编数）
        let t = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 12_000, currency: .jpy),
            occurredAt: now, source: .text
        )
        XCTAssertNil(settledMinor(for: t, base: .cny), "旧库外币行必须排除而非编数")
    }

    func testSettledMinorInactiveTransactionReturnsNil() {
        // 已删除/已冲销的交易不参与统计
        var t = fxExpense(12_000, .jpy, effectMinor: 60_000, effectCurrency: .cny, daysAgo: 1)
        t.financialStatus = .deleted
        XCTAssertNil(settledMinor(for: t, base: .cny))
    }

    // MARK: ② CashflowEngine 折算

    func testCashflowIncludesForeignWithSnapshot() {
        let flow = CashflowEngine.cashflow(
            transactions: [
                cnyExpense(50_000, daysAgo: 1),
                fxExpense(12_000, .jpy, effectMinor: 60_000, effectCurrency: .cny, daysAgo: 2),
            ],
            period: period(days: 7),
            currency: .cny
        )
        // 50,000 + 60,000 = 110,000（日元按快照汇率折算后并入）
        XCTAssertEqual(flow.expenseMinor, 110_000, "外币按快照汇率折算进现金流")
    }

    func testCashflowExcludesForeignWithoutSnapshot() {
        let noSnapshot = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 12_000, currency: .jpy),
            occurredAt: now.addingTimeInterval(-86_400), source: .text
        )
        let flow = CashflowEngine.cashflow(
            transactions: [cnyExpense(50_000, daysAgo: 1), noSnapshot],
            period: period(days: 7), currency: .cny
        )
        XCTAssertEqual(flow.expenseMinor, 50_000, "无快照的旧外币行仍被排除（不崩）")
    }

    // MARK: ③ SpendingEngine.byCategory 折算

    func testByCategoryIncludesForeign() {
        let cat = CategoryID()
        let categories = [CategoryRecord(id: cat, name: "餐饮")]
        let slices = SpendingEngine.byCategory(
            transactions: [
                cnyExpense(50_000, daysAgo: 1, category: cat),
                fxExpense(12_000, .jpy, effectMinor: 60_000, effectCurrency: .cny, daysAgo: 2, category: cat),
            ],
            categories: categories,
            period: period(days: 7),
            currency: .cny
        )
        XCTAssertEqual(slices.first?.totalMinor, 110_000, "外币折算后进分类榜")
        XCTAssertEqual(slices.first?.count, 2)
    }

    // MARK: ④ LedgerAnalytics.monthlySeries 折算

    func testMonthlySeriesIncludesForeign() {
        let series = LedgerAnalytics.monthlySeries(
            transactions: [
                cnyExpense(50_000, daysAgo: 1),
                fxExpense(12_000, .jpy, effectMinor: 60_000, effectCurrency: .cny, daysAgo: 2),
            ],
            months: 1, reference: now, currency: .cny, calendar: calendar
        )
        let total = series.reduce(Int64(0)) { $0 + $1.expenseMinor }
        XCTAssertEqual(total, 110_000, "外币折算后进月度趋势")
    }

    // MARK: ⑤ SavingsEngine.summary 折算

    func testSavingsSummaryIncludesForeign() {
        let savings = SavingsEngine.summary(
            transactions: [
                Transaction(
                    accountID: AccountID(), type: .income,
                    amount: Money(unchecked: 200_000, currency: .cny),
                    occurredAt: now.addingTimeInterval(-86_400), source: .text
                ),
                fxExpense(12_000, .jpy, effectMinor: 60_000, effectCurrency: .cny, daysAgo: 2),
            ],
            period: period(days: 30),
            currency: .cny
        )
        // 收入 200,000 − 支出 60,000 = 结余 140,000 → 率 70%
        XCTAssertEqual(savings.expenseMinor, 60_000, "外币折算后进储蓄统计")
        XCTAssertEqual(savings.ratePercent ?? 0, 70.0, accuracy: 0.1)
    }

    // MARK: ⑥ SpendingPace 折算

    func testSpendingPaceIncludesForeign() {
        let daily = SpendingPace.dailyExpense(
            transactions: [
                fxExpense(30_000, .jpy, effectMinor: 150_000, effectCurrency: .cny, daysAgo: 1),
            ],
            reference: now, currency: .cny, lookbackDays: 7
        )
        // 150,000 / 7 天 ≈ 21,429/天
        XCTAssertGreaterThan(daily, 20_000, "外币折算后进日均支出")
    }
}
