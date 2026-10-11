import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct

/// 第 17 轮 TDD：**跨页面"同一个数字"必须相等**（第 8 轮统一了区间，这一轮比的是值）。
///
/// 用户会在四个地方看到"本月支出"：首页卡片、账本概览、分析页的趋势图/分类构成、
/// 全部交易页的合计；Ask 也会答同一个问题。它们各自由不同引擎算，
/// 只要有一个口径差一点（币种、退款、转账、算不算数），用户就会抓到"两个页面不一样"。
final class CrossSurfaceNumberTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    private func tx(_ type: TransactionType, _ minor: Int64, daysAgo: Double,
                    currency: CurrencyCode = .cny,
                    category: CategoryID? = nil,
                    status: FinancialStatus = .active,
                    workflow: WorkflowStatus = .confirmed) -> Transaction {
        var t = Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: currency),
            occurredAt: now.addingTimeInterval(-daysAgo * 86_400),
            categoryID: category, source: .manual
        )
        t.financialStatus = status
        t.workflowStatus = workflow
        return t
    }

    /// 一份"什么都有"的账本：本月支出/退款/转账/收入/未确认/已删除/外币 + 上月的账。
    private func ledger(category: CategoryID) -> [Transaction] {
        [
            tx(.expense, 8_800, daysAgo: 1, category: category),
            tx(.expense, 4_500, daysAgo: 2, category: category),
            tx(.refund, 1_200, daysAgo: 3, category: category),        // 退款冲减支出
            tx(.transfer, 50_000, daysAgo: 4),                          // 转账不进不出
            tx(.income, 1_800_000, daysAgo: 5),
            tx(.expense, 9_999, daysAgo: 6, status: .deleted),           // 已删除：不算
            tx(.expense, 7_777, daysAgo: 7, workflow: .pendingConfirmation),         // 未确认：不算
            tx(.expense, 30_000, daysAgo: 8, currency: .usd),            // 外币：不并入人民币口径
            tx(.expense, 6_000, daysAgo: 40, category: category),        // 上月：不算本月
        ]
    }

    /// 五处"本月支出"必须相等：流水引擎 / 分类汇总 / 趋势图 / 列表合计 / Ask。
    func testThisMonthSpendAgreesAcrossEverySurface() {
        let categoryID = CategoryID()
        let category = CategoryRecord(id: categoryID, name: "餐饮")
        let transactions = ledger(category: categoryID)
        let period = currentMonthToDateInterval(reference: now, calendar: calendar)
        let expected: Int64 = 8_800 + 4_500 - 1_200        // 支出 − 退款；其余都不算

        // ① 流水引擎（首页卡片 / Ask / 可放心使用都走它）
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: cny)
        XCTAssertEqual(flow.expenseMinor, expected, "流水引擎")

        // ② 分类汇总（分析页「分类构成」、Ask 的"主要在：…"）
        let slices = SpendingEngine.byCategory(
            transactions: transactions, categories: [category], period: period, currency: cny
        )
        XCTAssertEqual(slices.reduce(Int64(0)) { $0 + $1.totalMinor }, expected, "分类汇总")

        // ③ 趋势图（账本页逐日支出）
        let trend = LedgerAnalytics.spendingTrend(
            transactions: transactions, period: period, granularity: .day,
            currency: cny, reference: now, calendar: calendar
        )
        let trendTotal = trend.reduce(Int64(0)) { $0 + $1.amountMinor }
        XCTAssertEqual(trendTotal, expected, "趋势图：\(trend.map { ($0.date, $0.amountMinor) })")

        // ④ 全部交易页的合计。注意：列表本身**不带周期**（它列全时段），
        // 所以要比"本月支出"必须先把列表筛到同一区间——这一步正是用户在明细里选本月时看到的东西。
        let inPeriod = transactions.filter { $0.occurredAt >= period.start && $0.occurredAt < period.end }
        let matched = TransactionListBuilder.matches(
            inPeriod, filter: .all, query: "",
            categoryNames: [categoryID: "餐饮"]
        )
        XCTAssertEqual(TransactionListBuilder.expenseTotal(matched), expected, "列表合计（同一区间）")

        // 全时段的合计当然更大（含上月那笔），但要**只算人民币**——
        // 此前 US$300 会被当成 ¥300 混进来（48,100 那种数就是这么来的）。
        let allTime = TransactionListBuilder.matches(
            transactions, filter: .all, query: "", categoryNames: [categoryID: "餐饮"]
        )
        XCTAssertEqual(TransactionListBuilder.expenseTotal(allTime), expected + 6_000,
                       "全时段合计 = 本月 12,100 + 上月 6,000（外币不并入）")

        // ⑤ Ask 的回答（用户会直接问"这个月花了多少"）
        let answer = AskEngine.answer(
            "这个月花了多少",
            context: AskContext(transactions: transactions, categories: [category],
                                currency: cny, timeZone: calendar.timeZone),
            reference: now, calendar: calendar
        )
        XCTAssertEqual(answer.keyMetrics.first?.valueMinor, expected, "Ask 回答")
        XCTAssertTrue(answer.headline.contains("121"), "headline 里的数字要对：\(answer.headline)")
    }

    /// 本月收入同理（转账不算收入、退款也不算收入）。
    func testThisMonthIncomeAgrees() {
        let transactions = ledger(category: CategoryID())
        let period = currentMonthToDateInterval(reference: now, calendar: calendar)
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: cny)
        XCTAssertEqual(flow.incomeMinor, 1_800_000, "只有那笔工资算收入")

        let answer = AskEngine.answer(
            "这个月收入多少",
            context: AskContext(transactions: transactions, categories: [], currency: cny,
                                timeZone: calendar.timeZone),
            reference: now, calendar: calendar
        )
        XCTAssertEqual(answer.keyMetrics.first?.valueMinor, flow.incomeMinor, "Ask 与流水引擎一致")
    }

    /// 结余 = 收入 − 支出，且在三处都对得上。
    func testNetFlowIsConsistentEverywhere() {
        let transactions = ledger(category: CategoryID())
        let period = currentMonthToDateInterval(reference: now, calendar: calendar)
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: cny)
        XCTAssertEqual(flow.netMinor, flow.incomeMinor - flow.expenseMinor)

        let answer = AskEngine.answer(
            "这个月结余多少",
            context: AskContext(transactions: transactions, categories: [], currency: cny,
                                timeZone: calendar.timeZone),
            reference: now, calendar: calendar
        )
        let metric = answer.keyMetrics.first { $0.label == "结余" }?.valueMinor
        XCTAssertEqual(metric, flow.netMinor)
    }

    /// 分类构成里的分类名必须与账本里的分类名一致（否则点击下钻会落到空列表）。
    func testCategoryNamesInDistributionMatchTheLedger() {
        let categoryID = CategoryID()
        let category = CategoryRecord(id: categoryID, name: "餐饮")
        let period = currentMonthToDateInterval(reference: now, calendar: calendar)
        let slices = SpendingEngine.byCategory(
            transactions: ledger(category: categoryID), categories: [category],
            period: period, currency: cny
        )
        XCTAssertEqual(slices.map(\.categoryName), ["餐饮"])
        // 没有分类的支出归入兜底分类名（与报表、列表同一处口径）
        let uncategorized = SpendingEngine.byCategory(
            transactions: [tx(.expense, 3_500, daysAgo: 1)], categories: [],
            period: period, currency: cny
        )
        XCTAssertEqual(uncategorized.first?.categoryName, CategoryFallback.name)
    }
}
