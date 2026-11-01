import XCTest
import Foundation
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// AnalysisHub：把散落在多个引擎里的**多维度指标**聚成一份快照，
/// 供「账本 → 分析」页顶部做洞察中枢（用户反馈"分析页太单薄"的根因是
/// 波动/贡献/储蓄率/现金流这些算好了却从没露脸）。
///
/// 门面不重复计算——输入全是现成引擎的输出，它只做**装配与口径标注**。
/// 冷启动守卫沿用各引擎的 nil 语义：样本不足的指标如实缺席，不编造。
final class AnalysisHubTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func tx(_ minor: Int64, _ daysAgo: Int, type: TransactionType = .expense,
                    category: CategoryID? = nil) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: now.addingTimeInterval(-Double(daysAgo) * 86_400),
            categoryID: category, source: .manual
        )
    }

    // MARK: ① 空账本

    /// 空账本：所有指标缺席（nil），绝不 NaN/Infinity——
    /// 分析页空态因此可以整体提示"积累中"，而不是摆一堆 0 和 NaN。
    func testEmptyLedgerYieldsNoMetrics() {
        let snapshot = AnalysisHub.build(
            cashflow: nil, savings: nil, dailyExpense: nil, volatility: nil,
            forecast: nil, timeline: nil, profile: nil, contribution: [],
            topGrowth: nil, currency: .cny
        )
        XCTAssertNil(snapshot.savingsRatePercent)
        XCTAssertNil(snapshot.dailyExpenseMinor)
        XCTAssertNil(snapshot.volatilityPercent)
        XCTAssertNil(snapshot.forecastP50Minor)
        XCTAssertNil(snapshot.timelineMinimumMinor)
        XCTAssertNil(snapshot.topGrowth)
        XCTAssertNil(snapshot.cashflow, "空账本结余也应缺席")
        XCTAssertTrue(snapshot.contribution.isEmpty)
        XCTAssertFalse(snapshot.hasAnyMetric, "空账本不该声称有任何指标")
    }

    // MARK: ② 样本充足时指标齐全 + 波动转为占比

    /// 波动 σ 是绝对额（分）；换算成"占日均的百分比"才有可比性
    /// （σ=2000 分、日均 10000 分 → 20%，"忽多忽少"程度一目了然）。
    func testVolatilityBecomesShareOfDaily() {
        let snapshot = AnalysisHub.build(
            cashflow: nil, savings: nil,
            dailyExpense: 10_000, volatility: 2_000,
            forecast: nil, timeline: nil, profile: nil, contribution: [],
            topGrowth: nil, currency: .cny
        )
        XCTAssertEqual(snapshot.dailyExpenseMinor, 10_000)
        XCTAssertEqual(snapshot.volatilityPercent!, 20.0, accuracy: 0.01)
    }

    /// 日均为 0（或 nil）时波动占比不能除零 → 缺席，不给 Infinity。
    func testVolatilityShareGuardedAgainstZeroDaily() {
        let snapshot = AnalysisHub.build(
            cashflow: nil, savings: nil,
            dailyExpense: 0, volatility: 2_000,
            forecast: nil, timeline: nil, profile: nil, contribution: [],
            topGrowth: nil, currency: .cny
        )
        XCTAssertNil(snapshot.volatilityPercent, "除零会造出 Infinity，必须缺席")
        XCTAssertFalse(snapshot.volatilityPercent?.isInfinite ?? false)
    }

    // MARK: ③ 收支结余进快照 + metrics

    /// 记过账就有结余——分析卡不该消失（此前 hasAnyMetric 忽略 cashflow，导致空账本分析页整体空态）。
    func testCashflowEntersSnapshotAndMetrics() {
        // 引擎真算：收 1000、支 700 → 结余 +300
        let flow = CashflowEngine.cashflow(
            transactions: [
                tx(1_000_000, 3, type: .income),
                tx(700_000, 2),
            ],
            period: DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now),
            currency: .cny
        )
        let snapshot = AnalysisHub.build(
            cashflow: flow, savings: nil, dailyExpense: nil, volatility: nil,
            forecast: nil, timeline: nil, profile: nil, contribution: [],
            topGrowth: nil, currency: .cny
        )
        XCTAssertEqual(snapshot.cashflow?.netMinor, 300_000)
        XCTAssertTrue(snapshot.hasAnyMetric, "记过账就不该整体空态")
        let metrics = AnalysisMatrix.metrics(from: snapshot, periodName: "本月")
        XCTAssertEqual(metrics.first?.id, "net", "结余格排在最前")
        XCTAssertTrue(metrics.first?.value.contains("3,000") ?? false, "结余值可读（300000 分 = ¥3,000）")
    }

    // MARK: ④ 储蓄率取引擎的权威值

    func testSavingsRateComesFromEngine() {
        // 用引擎真算（SavingsSummary 初始化是 internal）：收 1000、支 700 → 率 30%
        let savings = SavingsEngine.summary(
            transactions: [
                tx(1_000_000, 3, type: .income),
                tx(700_000, 2),
            ],
            period: DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now),
            currency: .cny
        )
        let snapshot = AnalysisHub.build(
            cashflow: nil, savings: savings, dailyExpense: nil, volatility: nil,
            forecast: nil, timeline: nil, profile: nil, contribution: [],
            topGrowth: nil, currency: .cny
        )
        XCTAssertEqual(snapshot.savingsRatePercent!, 30.0, accuracy: 0.01)
        XCTAssertEqual(snapshot.savingsObservedDays, savings.observedDays, "观察天数要带出来，展示层据此诚实标注")
    }

    // MARK: ④ 预测区间

    func testForecastRangeIsExposed() {
        let forecast = ExpenseForecast(
            p10Minor: 40_000, p50Minor: 50_000, p90Minor: 70_000,
            currency: .cny, days: 30, basedOnDays: 25,
            seed: 1
        )
        let snapshot = AnalysisHub.build(
            cashflow: nil, savings: nil, dailyExpense: nil, volatility: nil,
            forecast: forecast, timeline: nil, profile: nil, contribution: [],
            topGrowth: nil, currency: .cny
        )
        XCTAssertEqual(snapshot.forecastP50Minor, 50_000)
        XCTAssertEqual(snapshot.forecastP10Minor, 40_000)
        XCTAssertEqual(snapshot.forecastP90Minor, 70_000)
        XCTAssertEqual(snapshot.forecastDays, 30)
    }

    // MARK: ⑤ topGrowth = 涨幅最大的正增长分类

    func testTopGrowthIsLargestPositiveTrend() {
        // 用引擎真算（CategoryTrend 初始化是 internal）：
        // 外卖本期 2000、上期 1000（+100%）；交通本期 500、上期 600（-16.7%）；
        // 日用本期 300、上期 290（+3.4%）。
        let food = CategoryID(), transit = CategoryID(), daily = CategoryID()
        let categories = [
            CategoryRecord(id: food, name: "外卖"),
            CategoryRecord(id: transit, name: "交通"),
            CategoryRecord(id: daily, name: "日用"),
        ]
        let current = DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now)
        let previous = DateInterval(start: now.addingTimeInterval(-14 * 86_400), end: now.addingTimeInterval(-7 * 86_400))
        let trends = LedgerAnalytics.categoryTrends(
            transactions: [
                tx(200_000, 3, category: food), tx(50_000, 3, category: transit), tx(30_000, 3, category: daily),
                tx(100_000, 10, category: food), tx(60_000, 10, category: transit), tx(29_000, 10, category: daily),
            ],
            categories: categories, current: current, previous: previous, currency: .cny
        )
        let picked = AnalysisHub.largestGrowth(in: trends)
        XCTAssertEqual(picked?.name, "外卖")
        // 下跌的绝不当选（"超支主因"必须是涨的）
        let allDown = LedgerAnalytics.categoryTrends(
            transactions: [tx(50_000, 3, category: transit), tx(60_000, 10, category: transit)],
            categories: [CategoryRecord(id: transit, name: "交通")],
            current: current, previous: previous, currency: .cny
        )
        XCTAssertNil(AnalysisHub.largestGrowth(in: allDown), "全线下跌时没有'超支主因'")
    }

    // MARK: ⑥ 贡献归因排序

    /// contribution 是引擎算好的"超支主因"，门面原样透传（不改数值）。
    func testContributionPassedThrough() {
        // 用引擎真算（ContributionSlice 初始化是 internal）：
        // 外卖本期 2000、上期 1000（+1000）；日用本期 300、上期 290（+10）。
        let food = CategoryID(), daily = CategoryID()
        let categories = [
            CategoryRecord(id: food, name: "外卖"),
            CategoryRecord(id: daily, name: "日用"),
        ]
        let current = DateInterval(start: now.addingTimeInterval(-7 * 86_400), end: now)
        let previous = DateInterval(start: now.addingTimeInterval(-14 * 86_400), end: now.addingTimeInterval(-7 * 86_400))
        let contribution = SpendingEngine.contribution(
            transactions: [
                tx(200_000, 3, category: food), tx(30_000, 3, category: daily),
                tx(100_000, 10, category: food), tx(29_000, 10, category: daily),
            ],
            categories: categories, current: current, baseline: previous, currency: .cny
        )
        let snapshot = AnalysisHub.build(
            cashflow: nil, savings: nil, dailyExpense: nil, volatility: nil,
            forecast: nil, timeline: nil, profile: nil, contribution: contribution,
            topGrowth: nil, currency: .cny
        )
        XCTAssertEqual(snapshot.contribution.map { $0.categoryName }, ["外卖", "日用"], "按 delta 降序透传")
        XCTAssertEqual(snapshot.contribution.first?.categoryName, "外卖")
    }
}
