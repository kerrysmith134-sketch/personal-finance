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
