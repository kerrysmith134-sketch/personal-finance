import Foundation
import YuzhangDomain
import YuzhangFinance

// AnalysisHub：「账本 → 分析」页的**洞察中枢门面**。
//
// 背景（用户反馈"分析页太单薄，多维度分析和洞察应该在这里体现"）：
// 根因不是缺引擎——波动 σ、超支贡献、储蓄率、30 天现金流这些指标
// 引擎早就算好了，只是从没在分析页露脸。本门面把散落在多个引擎的
// 输出**聚成一份快照**，供分析页顶部做洞察中枢。
//
// 三条纪律：
// 1. **不重复计算**：输入全是现成引擎的输出，门面只做装配与口径标注；
// 2. **冷启动守卫沿用各引擎的 nil 语义**：样本不足的指标如实缺席（nil），
//    绝不摆一堆 0 和 NaN 冒充"分析"；
// 3. **口径换算只做一次**：波动 σ（绝对额）→ 占日均的百分比，才有跨期可比性。

/// 分析页本期核心指标的**一份快照**。每个指标都可能是 nil（样本不足/引擎缺席），
/// `hasAnyMetric` 供空态判定：全 nil 时分析页整体提示"积累中"，而不是摆空格子。
public struct AnalysisSnapshot: Sendable {
    // MARK: 支出节奏（近 30 天口径，与 Safe-to-Spend 同源）
    /// 本期收支结余（引擎权威值；空账本 → nil）。
    public var cashflow: CashflowSummary?
    /// 日均支出（近 30 天，分）。
    public var dailyExpenseMinor: Int64?
    /// 日均波动 σ 占日均的**百分比**（σ/日均×100）。0=每日均匀，越大越"忽多忽少"。
    public var volatilityPercent: Double?

    // MARK: 储蓄
    /// 储蓄率 %（月结余/月收入，引擎权威值；收入 0 → nil）。
    public var savingsRatePercent: Double?
    /// 储蓄率的观察天数：不足一个月时展示层要诚实标注，不当作"月储蓄"。
    public var savingsObservedDays: Int?

    // MARK: 未来支出预测（蒙特卡洛）
    public var forecastP50Minor: Int64?
    public var forecastP10Minor: Int64?
    public var forecastP90Minor: Int64?
    public var forecastDays: Int?

    // MARK: 30 天现金流轨迹
    /// 未来 30 天现金最低点（分）。
    public var timelineMinimumMinor: Int64?
    /// 缓冲被击穿的日期（nil = 30 天内不会击穿缓冲）。
    public var timelineBreachDate: Date?

    // MARK: 超支归因（"这个月为什么多了"）
    /// 各分类对超支的贡献（引擎已按正贡献归一化、降序）。空账本 → 空数组。
    public var contribution: [SpendingEngine.ContributionSlice] = []
    /// 涨幅最大的正增长分类（"超支主因"，全线下跌时为 nil）。
    public var topGrowth: CategoryTrend?

    /// 是否有任何一个指标可用（空账本 → false，分析页整体空态）。
    /// 收支结余也算一个指标——记过账就有值，分析卡不该消失。
    public var hasAnyMetric: Bool {
        cashflow != nil
            || dailyExpenseMinor != nil
            || savingsRatePercent != nil
            || forecastP50Minor != nil
            || timelineMinimumMinor != nil
            || !contribution.isEmpty
            || topGrowth != nil
    }

    public init() {}
}

public enum AnalysisHub {
    /// 装配一份分析快照。所有参数都可 nil（对应引擎缺席/冷启动），门面据此让指标缺席。
    /// - Parameters:
    ///   - dailyExpense: 近 30 天日均支出（分，来自 `SpendingPace.dailyExpense`）。
    ///   - volatility: 近 30 天逐日支出标准差（分，来自 `SpendingPace.dailyExpenseVolatility`）。
    ///   - savings: 储蓄汇总（来自 `SavingsEngine.summary`）。
    ///   - forecast: 未来支出预测（来自 `ForecastEngine.expenseForecast`）。
    ///   - timeline: 30 天现金流轨迹（来自 `CashFlowTimelineEngine.project`）。
    ///   - contribution: 超支归因（来自 `SpendingEngine.contribution`）。
    ///   - topGrowth: 直接给定"超支主因"；传 nil 时会从 `trends` 里自动挑。
    ///   - trends: 分类环比（供 `largestGrowth` 自动挑主因）。
    public static func build(
        cashflow: CashflowSummary?,
        savings: SavingsSummary?,
        dailyExpense: Int64?,
        volatility: Double?,
        forecast: ExpenseForecast?,
        timeline: CashFlowTimeline?,
        profile: PersonalProfile?,
        contribution: [SpendingEngine.ContributionSlice],
        topGrowth: CategoryTrend?,
        trends: [CategoryTrend] = [],
        currency: CurrencyCode
    ) -> AnalysisSnapshot {
        var snapshot = AnalysisSnapshot()

        // 支出节奏：只有"日均有值且 > 0"才算得出波动占比（否则除零 → Infinity）。
        if let daily = dailyExpense, daily > 0 {
            snapshot.dailyExpenseMinor = daily
            if let sigma = volatility, sigma > 0 {
                snapshot.volatilityPercent = Double(sigma) / Double(daily) * 100
            }
        }

        // 储蓄：直接取引擎权威值 + 带出观察天数（展示层据此诚实标注口径）。
        if let savings {
            snapshot.savingsRatePercent = savings.ratePercent
            snapshot.savingsObservedDays = savings.observedDays
        }

        // 未来预测：引擎冷启动时返回 nil，这里如实缺席。
        if let forecast {
            snapshot.forecastP50Minor = forecast.p50Minor
            snapshot.forecastP10Minor = forecast.p10Minor
            snapshot.forecastP90Minor = forecast.p90Minor
            snapshot.forecastDays = forecast.days
        }

        // 现金流轨迹：最低点 + 击穿日（击穿日 nil = 30 天内安全）。
        if let timeline {
            snapshot.timelineMinimumMinor = timeline.minimum.balanceMinor
            snapshot.timelineBreachDate = timeline.breachDate
        }

        // 超支归因：原样透传（引擎已排序，不改数值——INV-02 门面不产生真值）。
        snapshot.contribution = contribution

        // 超支主因：优先用调用方给定的；否则从分类环比里自动挑最大的正增长。
        snapshot.topGrowth = topGrowth ?? largestGrowth(in: trends)

        _ = profile   // 预留：画像口径充足度（D1–D4）供展示层"数据成熟度"标注
        _ = currency
        // 收支结余：引擎权威值（收入/支出/结余），记过账就有值。
        snapshot.cashflow = cashflow
        return snapshot
    }

    /// 从分类环比里挑**涨幅最大的正增长**分类（"超支主因"）。
    /// - 全线下跌或无环比（changePercent 全 nil）→ nil：没有"主因"时不编一个。
    /// - 只认涨的：跌幅最大的分类绝不是"超支主因"。
    public static func largestGrowth(in trends: [CategoryTrend]) -> CategoryTrend? {
        trends
            .filter { ($0.changePercent ?? 0) > 0 }
            .max { ($0.changePercent ?? 0) < ($1.changePercent ?? 0) }
    }
}
