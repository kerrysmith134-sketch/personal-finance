import Foundation

// 审计 P1-10「Forecast Backtesting」的留痕实体（Data 层能持久化，所以放在 Domain）。
//
// 为什么要把预测"存下来"再比：走查式回测（ForecastEngine.backtest）是在今天的数据上
// **重新模拟**当时的预测——它证明的是"模型在历史上表现如何"，不是"当时发出去的那条预测
// 后来兑现了没有"。真正的校准闭环必须记录**当时实际发布的数字**，到期后与实际对账。

/// 一次发布出去的支出预测（区间 + 中位数），到期后回填实际值。
public struct ForecastRecord: Hashable, Codable, Sendable {
    /// 一天一条：`yyyy-MM-dd`（用户时区的自然日）。
    public let id: String
    public let madeAt: Date
    public let horizonDays: Int
    public let currency: String
    public let p10Minor: Int64
    public let p50Minor: Int64
    public let p90Minor: Int64
    /// 上一同长度周期的实际支出（有则可算"方向准确率"）。
    public let baselineMinor: Int64?
    /// 发布预测时看到的账本版本（证据要能对应到具体一版数据）。
    public let ledgerVersion: Int64
    public let inputSnapshot: String
    public let modelVersion: String
    /// 分段校准键（收入规律 × 记账密度 × 账本年龄）：同一类账本才放在一起比。
    public let segment: String?
    /// 到期后回填：这 `horizonDays` 天的实际净支出。
    public var actualMinor: Int64?
    public var evaluatedAt: Date?

    public init(
        id: String, madeAt: Date, horizonDays: Int, currency: String,
        p10Minor: Int64, p50Minor: Int64, p90Minor: Int64, baselineMinor: Int64?,
        ledgerVersion: Int64, inputSnapshot: String, modelVersion: String,
        segment: String? = nil, actualMinor: Int64? = nil, evaluatedAt: Date? = nil
    ) {
        self.id = id
        self.madeAt = madeAt
        self.horizonDays = horizonDays
        self.currency = currency
        self.p10Minor = p10Minor
        self.p50Minor = p50Minor
        self.p90Minor = p90Minor
        self.baselineMinor = baselineMinor
        self.ledgerVersion = ledgerVersion
        self.inputSnapshot = inputSnapshot
        self.modelVersion = modelVersion
        self.segment = segment
        self.actualMinor = actualMinor
        self.evaluatedAt = evaluatedAt
    }

    /// 预测窗口是否已经完整过去（可以对账了）。
    public func isMatured(at now: Date) -> Bool {
        madeAt.addingTimeInterval(Double(max(1, horizonDays)) * 86_400) <= now
    }

    public var isEvaluated: Bool { actualMinor != nil }
}

/// 每日预测记录的自然日键（同一自然日只记第一条，避免日内随账本漂移反复覆盖）。
public enum ForecastRecordDay {
    public static func key(for date: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }
}
