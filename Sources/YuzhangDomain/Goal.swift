import Foundation

// 目标（L0 语义：目标是用户显式创建的财务对象，不是 AI 推断）。
// 从 Finance 移入 Domain：GoalDefinition 是纯值类型，Data/Finance/Product 都要用。

public enum GoalStatus: String, Codable, Sendable {
    case active
    case paused
    case achieved
    case abandoned
}

/// 目标进度状态（GoalEngine 计算，非持久化枚举）。
public enum GoalPaceStatus: String, Sendable {
    case onTrack, atRisk, offTrack, achieved, insufficientData
    /// 截止日已过且未达成。
    /// 单独一档而不是并进 `offTrack`：截止日没了，"每月需存多少"这个问题本身就不成立
    /// （此前会按"剩余 ÷ 1/3 个月"算出一个 3 倍于剩余的荒唐数，还显示在目标卡上）。
    case overdue
}

public struct GoalDefinition: Hashable, Codable, Sendable {
    public let id: GoalID
    public var name: String
    public var targetMinor: Int64
    public var currency: CurrencyCode
    public var deadline: Date?
    public var createdAt: Date

    public init(
        id: GoalID = GoalID(), name: String, targetMinor: Int64,
        currency: CurrencyCode, deadline: Date?, createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.targetMinor = targetMinor
        self.currency = currency
        self.deadline = deadline
        self.createdAt = createdAt
    }
}
