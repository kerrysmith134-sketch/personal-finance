import Foundation

// Personal Financial Model 的记忆条目（docs/13 §1.04，规格 L3-L5 的持久化载体）。
// 关键约束（冻结）：
//   - 记忆必须带来源（source）与置信度（confidence），不得凭空产生
//   - 行为偏好需要多次证据（evidenceCount），一次性行为不得固化为偏好
//   - 记忆可被取代（supersededBy），但永不反向修改 Ledger（INV-15 Learning Firewall）
//   - 每条记忆限定 scope（观察窗口天数），避免用一年前的行为解释今天

public enum MemoryKind: String, Codable, Sendable, CaseIterable {
    /// 用户明确说过的（最高优先）
    case userStatement
    /// 用户显式设定的偏好
    case explicitPreference
    /// 从重复行为中确认的模式（需过 Learning Firewall）
    case behavioralPattern
    /// 推断出的偏好（最弱，仅作参考）
    case inferredPreference
    /// 商户 → 分类映射（已有的学习闭环归宿）
    case merchantMapping
    /// 预测校准参数（模型版本相关）
    case calibration
}

/// 记忆的事实层级：谁说的、多可信。
public struct MemoryItem: Hashable, Codable, Sendable {
    public let id: MemoryID
    public let kind: MemoryKind
    /// 记忆键（如 "preference.spending.weekend"、"merchant.星巴克.category"）。
    public let key: String
    /// 记忆值（人类可读，UI 直接展示）。
    public let value: String
    /// 来源（"user" / "learning:transaction" / "engine:recurring" …）。
    public let source: String
    /// 置信度 0…1。
    public let confidence: Double
    /// 支撑证据条数（< 门槛不得成为 behavioralPattern）。
    public let evidenceCount: Int
    /// 观察窗口（天）。
    public let scopeDays: Int
    public let createdAt: Date
    /// 被哪条记忆取代（nil = 未被取代）。
    public var supersededBy: MemoryID?
    /// 用户主动撤销（保留记录但不生效）。
    public var isRevoked: Bool

    public init(
        id: MemoryID = MemoryID(),
        kind: MemoryKind,
        key: String,
        value: String,
        source: String,
        confidence: Double,
        evidenceCount: Int = 1,
        scopeDays: Int = 90,
        createdAt: Date,
        supersededBy: MemoryID? = nil,
        isRevoked: Bool = false
    ) {
        self.id = id
        self.kind = kind
        self.key = key
        self.value = value
        self.source = source
        self.confidence = confidence
        self.evidenceCount = evidenceCount
        self.scopeDays = scopeDays
        self.createdAt = createdAt
        self.supersededBy = supersededBy
        self.isRevoked = isRevoked
    }

    /// 生效中：既未被新版本取代，也未被用户撤销。
    public var isActive: Bool { supersededBy == nil && !isRevoked }
}

/// 记忆来源类型（审计与可解释性）。
public enum MemorySource: String, Codable, Sendable {
    case user
    case learning
    case engine
}
