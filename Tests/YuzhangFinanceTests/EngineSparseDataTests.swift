import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第三季 R21–R25：**引擎在"数据少/数据怪"时的口径**。
///
/// 这一层错了不会崩，只会给出一个看起来正常、实际站不住的结论——
/// 比如把退款当收入、样本不足还给月化、把已作废的钱算进储蓄率。
final class EngineSparseDataTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var ref: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    private func tx(
        _ type: TransactionType, _ minor: Int64, at date: Date,
        status: FinancialStatus = .active
    ) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: date, source: .manual, financialStatus: status
        )
    }

    // MARK: - R21：收入模型不把退款/校准当收入

    func testIncomeModelIgnoresRefundsAndAdjustments() {
        // 收入模型要求 ≥3 笔、间隔 20–35 天：三个月固定工资
        let txs = [
            tx(.income, 1_000_000, at: ref.addingTimeInterval(-65 * 86_400)),
            tx(.income, 1_000_000, at: ref.addingTimeInterval(-35 * 86_400)),
            tx(.income, 1_000_000, at: ref.addingTimeInterval(-5 * 86_400)),
            tx(.refund, 300_000, at: ref.addingTimeInterval(-3 * 86_400)),
            tx(.adjustment, 500_000, at: ref.addingTimeInterval(-2 * 86_400)),
        ]
        let model = IncomeModelEngine.model(transactions: txs, currency: .cny, reference: ref)
        let model2 = try? XCTUnwrap(model)
        XCTAssertNotNil(model2, "两个月固定工资应能识别出收入模型")
        if let model2 {
            XCTAssertEqual(model2.medianAmountMinor, 1_000_000,
                           "中位收入不能被退款/校准抬高（它们是回款，不是挣的）")
            XCTAssertEqual(model2.occurrences, 3, "只数真正的收入笔数")
        }
    }

    /// 全部是退款/校准、没有工资 → 不识别出收入模型（返回 nil），不能拿回款当月收入。
    func testIncomeModelWithoutRealIncomeIsNil() {
        let txs = [
            tx(.refund, 300_000, at: ref.addingTimeInterval(-3 * 86_400)),
            tx(.adjustment, 500_000, at: ref.addingTimeInterval(-2 * 86_400)),
        ]
        XCTAssertNil(IncomeModelEngine.model(transactions: txs, currency: .cny, reference: ref))
    }

    // MARK: - R22：储蓄摘要的储蓄率边界（零/无收入 → nil 而不是 0 或 Inf）

    func testSavingsRateIsNilWithoutIncome() {
        let period = DateInterval(start: ref.addingTimeInterval(-30 * 86_400), end: ref.addingTimeInterval(1))
        let summary = SavingsEngine.summary(
            transactions: [tx(.expense, 50_000, at: ref.addingTimeInterval(-86_400))],
            period: period, currency: .cny, calendar: calendar
        )
        XCTAssertNil(summary.ratePercent, "没有收入时储蓄率没有定义（0% 会被读成'月光'）")
        XCTAssertLessThanOrEqual(summary.savedMinor, 0)
    }

    // MARK: - R23：异常日的样本门槛

    /// 样本太少的月份不该报"异常日"（一天的数据没有基线）。
    func testAnomalousDaysNeedEnoughSamples() {
        let period = DateInterval(start: ref.addingTimeInterval(-10 * 86_400), end: ref.addingTimeInterval(1))
        let days = LedgerAnalytics.anomalousDays(
            transactions: [tx(.expense, 20_000, at: ref.addingTimeInterval(-86_400))],
            period: period, currency: .cny, timeZone: calendar.timeZone
        )
        XCTAssertTrue(days.isEmpty, "只有 1 天数据时不报异常（没有基线可比）")
    }

    // MARK: - R24：预测在极稀疏数据下的确定性

    /// 同一输入必须给出同一预测（INV-17：可重放）；空数据 → nil。
    func testForecastIsDeterministicAndNilWithoutData() {
        let period = DateInterval(start: ref.addingTimeInterval(-30 * 86_400), end: ref.addingTimeInterval(1))
        _ = period
        let txs = (1...5).map { tx(.expense, Int64($0 * 1_000), at: ref.addingTimeInterval(-Double($0) * 86_400)) }
        let first = ForecastEngine.expenseForecast(
            transactions: txs, reference: ref, currency: .cny, seed: 42, simulations: 100
        )
        let second = ForecastEngine.expenseForecast(
            transactions: txs, reference: ref, currency: .cny, seed: 42, simulations: 100
        )
        XCTAssertEqual(first, second, "同输入同 seed → 同结果（可重放）")

        let empty = ForecastEngine.expenseForecast(
            transactions: [], reference: ref, currency: .cny
        )
        XCTAssertNil(empty, "没有历史数据时不给预测（不编数）")
    }

    // MARK: - R25：作废交易不参与任何引擎口径

    func testReversedTransactionsAreExcludedEverywhere() {
        let period = DateInterval(start: ref.addingTimeInterval(-30 * 86_400), end: ref.addingTimeInterval(1))
        let txs = [
            tx(.expense, 50_000, at: ref.addingTimeInterval(-2 * 86_400)),
            tx(.expense, 90_000, at: ref.addingTimeInterval(-3 * 86_400), status: .reversed),
            tx(.income, 100_000, at: ref.addingTimeInterval(-4 * 86_400)),
            tx(.income, 500_000, at: ref.addingTimeInterval(-5 * 86_400), status: .deleted),
        ]
        let flow = CashflowEngine.cashflow(transactions: txs, period: period, currency: .cny)
        XCTAssertEqual(flow.expenseMinor, 50_000)
        XCTAssertEqual(flow.incomeMinor, 100_000)
        let savings = SavingsEngine.summary(transactions: txs, period: period, currency: .cny, calendar: calendar)
        XCTAssertEqual(savings.savedMinor, 50_000, "已作废的收入/支出都不进储蓄")
    }
}
