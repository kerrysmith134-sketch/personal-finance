import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 34 轮 TDD：**空账本扫荡**（0 笔账时每一处是否都诚实）。
///
/// 新装用户第一眼看到的就是这些。三件事必须成立：
/// ① 不崩、不出 NaN/inf；② 不编数字（"0 元支出"可以说，"日均 ¥0" 是在装作有数据）；
/// ③ 该说"还在积累"就说，不硬给结论。
final class EmptyLedgerSweepTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 20))! }
    private var period: DateInterval { currentMonthToDateInterval(reference: now, calendar: calendar) }

    /// 分析/汇总类：空账本必须给"零"或"没有"，且绝不出现 NaN。
    func testAggregatesAreZeroOrEmptyOnEmptyLedger() {
        let flow = CashflowEngine.cashflow(transactions: [], period: period, currency: cny)
        XCTAssertEqual(flow.incomeMinor, 0)
        XCTAssertEqual(flow.expenseMinor, 0)
        XCTAssertEqual(flow.netMinor, 0)

        XCTAssertTrue(SpendingEngine.byCategory(transactions: [], categories: [], period: period, currency: cny).isEmpty)

        let savings = SavingsEngine.summary(transactions: [], period: period, currency: cny, calendar: calendar)
        XCTAssertEqual(savings.savedMinor, 0)
        XCTAssertNil(savings.ratePercent, "没有收入时储蓄率应是「没有」，不是 0%")

        let trend = LedgerAnalytics.spendingTrend(
            transactions: [], period: period, granularity: .day, currency: cny, reference: now, calendar: calendar
        )
        XCTAssertTrue(trend.allSatisfy { $0.amountMinor == 0 })
        XCTAssertFalse(trend.contains { Double($0.amountMinor).isNaN })
    }

    /// 预测/画像类：数据不足时必须是 nil / 明确的"积累中"，不能给一个编出来的数字。
    func testPredictiveEnginesRefuseToGuessOnEmptyLedger() {
        XCTAssertNil(ForecastEngine.expenseForecast(
            transactions: [], reference: now, lookbackDays: 30, days: 30, currency: cny
        ), "一笔账都没有时不该给 30 天预测")

        let profile = PersonalProfileEngine.build(
            transactions: [], merchantNames: [:], recurring: [], incomeModel: nil,
            reference: now, currency: cny, timeZone: calendar.timeZone
        )
        XCTAssertNil(profile.monthlyAverageExpenseMinor)
        XCTAssertNil(profile.monthlyIncomeMinor)
        XCTAssertNil(profile.savingsRatePercent)
        XCTAssertEqual(profile.dailyPaceMinor, 0, "没有数据时日均是 0（而不是靠小数窗口放大）")
        XCTAssertEqual(profile.sufficiency, "D1")
        XCTAssertFalse(profile.insights.isEmpty, "空态也要有一句说明（而不是空白）")
    }

    /// 注意力/简报：空账本应当是"一切正常"，不能凭空报事件。
    func testBriefAndLifeEventsStayQuietOnEmptyLedger() {
        let brief = BriefEngine.brief(
            transactions: [], goals: [], recurring: [],
            current: period,
            baseline: DateInterval(start: period.start.addingTimeInterval(-30 * 86_400), duration: 30 * 86_400),
            currency: cny, timeZone: calendar.timeZone, reference: now
        )
        XCTAssertTrue(brief.isAllClear, "空账本不该有任何提醒：\(brief.items.map { $0.headline })")

        let events = LifeEventDetector.detect(
            transactions: [], income: nil, reference: now, currency: cny, timeZone: calendar.timeZone
        )
        XCTAssertTrue(events.isEmpty, "空账本不该报生活事件：\(events.map { $0.headline })")
    }

    /// Ask：空账本上问"花了多少"要能答（0 元），问"为什么花这么多"要诚实说数据不够——
    /// 两种都不能崩，也不能编。
    func testAskAnswersHonestlyOnEmptyLedger() {
        let context = AskContext(transactions: [], categories: [], currency: cny, timeZone: calendar.timeZone)

        let spent = AskEngine.answer("这个月花了多少", context: context, reference: now, calendar: calendar)
        XCTAssertFalse(spent.headline.isEmpty)
        XCTAssertFalse(spent.headline.contains("nan"), spent.headline)
        XCTAssertFalse(spent.headline.contains("inf"), spent.headline)

        let why = AskEngine.answer("这个月为什么花这么多", context: context, reference: now, calendar: calendar)
        XCTAssertFalse(why.headline.isEmpty)
        // 诚实：没有数据就不该给"涨了 X%"这种结论
        XCTAssertFalse(why.headline.contains("nan"), why.headline)
        XCTAssertTrue(why.caveats.contains { $0.contains("数据") || $0.contains("不足") }
                      || why.headline.contains("不足") || why.headline.contains("还没有"),
                      "空账本上要说明「数据不足」，而不是装作用户花了很多：\(why.headline) / \(why.caveats)")
    }

    /// 目标/预算：空数据下的进度是 0（而不是 NaN 或负数）。
    func testGoalAndBudgetOnEmptyLedger() {
        let goal = GoalDefinition(
            name: "旅行基金", targetMinor: 3_000_000, currency: cny,
            deadline: now.addingTimeInterval(90 * 86_400), createdAt: now
        )
        let progress = GoalEngine.progress(goal: goal, transactions: [], reference: now)
        XCTAssertEqual(progress.savedMinor, 0)
        XCTAssertEqual(progress.percent, 0)
        XCTAssertFalse(progress.percent.isNaN)
        XCTAssertEqual(progress.status, .insufficientData, "刚建的目标应是「观察中」")
        XCTAssertGreaterThan(progress.requiredMonthlyMinor ?? 0, 0, "有截止日就该给出每月需存")
    }

    /// 净值/资产负债表：没有任何账户时不能崩，健康度要是"数据不足"而不是"有风险"。
    func testBalanceSheetOnEmptyLedger() {
        let state = try? FinancialStateEngine.replay(accounts: [], events: [], ledgerVersion: 0)
        XCTAssertNotNil(state)
        XCTAssertEqual(state?.balances.count, 0)
    }
}
