import Foundation
import YuzhangDomain
import YuzhangTrust

// Chief-of-Staff Runtime（规格 L8，docs/13 §1.12）——持续工作机制。
// 大原则（冻结）：
//   - 大部分事件应当 Silent（"Interesting ≠ Important"）
//   - 一切被打扰都必须计入 Attention Cost（INV-19），Attention Budget 与 Action Budget 分离
//   - Notification ≠ Intervention；推送门槛最高（Critical + 高可行动 + 高置信 + 无近期重复）
//   - Episode 是核心工作单元，状态必须可重放；Reopened 是必须存在的状态
//   - 没有值得处理的事就明确说「目前没有需要你处理的重要财务问题」（Negative Assurance）

// MARK: - 触发

/// Control Tower 触发源（iOS 无法 24/7 后台，因此全部由事件驱动）。
public enum ControlTowerTrigger: String, Codable, Sendable, CaseIterable {
    case appLaunch
    case transactionRecorded
    case stateChanged
    case goalChanged
    case forecastUpdated
    case scheduledReview
    case externalWorldEvent
    case actionCompleted
    case userRequested

    /// 是否值得跑一轮 Control Tower（避免每次交易都全量重算，Sprint 91 §40）。
    public var warrantsEvaluation: Bool {
        switch self {
        case .appLaunch, .scheduledReview, .userRequested, .externalWorldEvent, .forecastUpdated:
            return true
        case .transactionRecorded, .stateChanged, .goalChanged, .actionCompleted:
            return false   // 合并到下一次评估（Episode 内聚合）
        }
    }
}

/// Runtime 状态（规格 11 态；Idle 不是停止工作）。
public enum RuntimeStatus: String, Codable, Sendable, CaseIterable {
    case idle, observing, evaluating, planning, waitingForUser
    case executing, verifying, recovering, learning, degraded, paused
}

// MARK: - 干预

/// 干预通道（7 类）。Silent 是默认且占比最大的通道。
public enum InterventionType: String, Codable, Sendable, CaseIterable {
    case silent         // 不打扰（仅留档）
    case homeBrief      // 首页简报
    case insight        // 洞察卡
    case suggestion     // 建议
    case confirmation   // 需确认
    case actionProposal // 动作提案
    case urgentAlert    // 紧急提醒（唯一可推送）
}

/// 干预结果回流（规格要求：Intervention Precision ≥95% 必须可度量）。
public enum InterventionOutcome: String, Codable, Sendable, CaseIterable {
    case acted, viewed, dismissed, snoozed, ignored, explicitlyHelpful, explicitlyNotHelpful
}

/// 优先级（P0 最高；P4 默认不打扰）。
public enum PriorityLevel: String, Codable, Sendable, Comparable, CaseIterable {
    case p0 = "P0"   // 安全 / 流动性 / 硬约束
    case p1 = "P1"   // 债务 / 重大目标偏离 / 显著预测风险
    case p2 = "P2"   // 重大机会 / 优化
    case p3 = "P3"   // 行为洞察
    case p4 = "P4"   // 有趣信息（默认不打扰）

    public static func < (lhs: PriorityLevel, rhs: PriorityLevel) -> Bool {
        let order: [PriorityLevel] = [.p0, .p1, .p2, .p3, .p4]
        return (order.firstIndex(of: lhs) ?? 9) < (order.firstIndex(of: rhs) ?? 9)
    }

    /// 对应默认通道（P4 → silent）。
    public var defaultChannel: InterventionType {
        switch self {
        case .p0: return .urgentAlert
        case .p1: return .suggestion
        case .p2: return .insight
        case .p3: return .homeBrief
        case .p4: return .silent
        }
    }
}

/// 候选干预（进入仲裁的最小单元）。
public struct IntelligenceCandidate: Hashable, Sendable {
    public let id: String
    public let source: String
    public let title: String
    public let detail: String
    public let priority: PriorityLevel
    /// 重要程度（0…1）：影响金额/风险相对量级。
    public let materiality: Double
    /// 可行动价值（0…1）：用户在此时此地能做什么。
    public let interventionValue: Double
    /// 是否需要用户动手（需动手的才有资格要注意力）。
    public let requiresAction: Bool
    public let evidenceCount: Int
    public let expiresAt: Date?
    /// 同一 Episode 的重复候选用它去重。
    public let episodeKey: String

    public init(
        id: String = UUID().uuidString, source: String, title: String, detail: String,
        priority: PriorityLevel, materiality: Double, interventionValue: Double,
        requiresAction: Bool, evidenceCount: Int, expiresAt: Date? = nil, episodeKey: String
    ) {
        self.id = id
        self.source = source
        self.title = title
        self.detail = detail
        self.priority = priority
        self.materiality = materiality
        self.interventionValue = interventionValue
        self.requiresAction = requiresAction
        self.evidenceCount = evidenceCount
        self.expiresAt = expiresAt
        self.episodeKey = episodeKey
    }

    /// 仲裁得分：重要 × 可行动，优先级作为主序。
    public var score: Double { materiality * interventionValue }
}

/// 优先级判决记录（可审计：为什么选了它、和谁比过）。
public struct PriorityDecisionRecord: Hashable, Sendable {
    public let candidateID: String
    public let rank: Int
    public let score: Double
    public let competingCandidates: [String]
    public let selectedReason: String
    public let policyVersion: String
    public let createdAt: Date
}

// MARK: - 注意力预算

public struct AttentionBudget: Hashable, Sendable {
    public let dailyLimit: Int
    public let highPriorityLimit: Int
    public private(set) var consumed: Int

    public init(dailyLimit: Int, highPriorityLimit: Int, consumed: Int = 0) {
        self.dailyLimit = dailyLimit
        self.highPriorityLimit = highPriorityLimit
        self.consumed = consumed
    }

    public var remaining: Int { max(0, dailyLimit - consumed) }

    /// 高优先级（P0/P1）不受日常预算限制，其余消耗预算。预算耗尽则只能 Silent。
    public mutating func consume(for priority: PriorityLevel) -> Bool {
        if priority <= .p1 { return true }
        guard remaining > 0 else { return false }
        consumed += 1
        return true
    }
}

// MARK: - 通知策略

public struct QuietHours: Hashable, Sendable {
    public let startHour: Int   // 含
    public let endHour: Int     // 不含
    public init(startHour: Int = 22, endHour: Int = 8) {
        self.startHour = startHour
        self.endHour = endHour
    }
    /// 支持跨零点。
    public func contains(hour: Int) -> Bool {
        startHour <= endHour ? (hour >= startHour && hour < endHour)
                             : (hour >= startHour || hour < endHour)
    }
}

public struct NotificationPolicy: Hashable, Sendable {
    public let quietHours: QuietHours
    public let maxDailyNotifications: Int
    public let maxSameTopicNotifications: Int
    public let cooldownHours: Int
    public let escalationThreshold: Int

    public init(
        quietHours: QuietHours = QuietHours(),
        maxDailyNotifications: Int = 3,
        maxSameTopicNotifications: Int = 1,
        cooldownHours: Int = 24,
        escalationThreshold: Int = 3
    ) {
        self.quietHours = quietHours
        self.maxDailyNotifications = maxDailyNotifications
        self.maxSameTopicNotifications = maxSameTopicNotifications
        self.cooldownHours = cooldownHours
        self.escalationThreshold = escalationThreshold
    }

    public static func from(_ registry: PolicyRegistry) -> NotificationPolicy {
        NotificationPolicy(
            maxDailyNotifications: registry.int(.notificationMaxPerDay),
            cooldownHours: registry.int(.notificationCooldownHours)
        )
    }
}

public struct NotificationDecision: Hashable, Sendable {
    public let allowed: Bool
    public let reason: String
}

public enum NotificationGate {
    /// 推送四问：Critical 风险 + 高可行动 + 高置信 + 无近期重复。
    /// 任何一条不满足 → 降级为应用内（不推送）。
    public static func canPush(
        _ candidate: IntelligenceCandidate,
        policy: NotificationPolicy,
        history: [(episodeKey: String, at: Date)],
        now: Date,
        calendar: Calendar = .current
    ) -> NotificationDecision {
        guard candidate.priority == .p0 else {
            return NotificationDecision(allowed: false, reason: "非 P0（安全/流动性/硬约束）：应用内展示即可")
        }
        guard candidate.requiresAction else {
            return NotificationDecision(allowed: false, reason: "无用户可执行动作：只留档不打扰")
        }
        guard candidate.materiality >= 0.6 else {
            return NotificationDecision(allowed: false, reason: "重要度不足")
        }
        guard candidate.evidenceCount >= 2 else {
            return NotificationDecision(allowed: false, reason: "证据不足（需 ≥2 条）")
        }
        let hour = calendar.component(.hour, from: now)
        guard !policy.quietHours.contains(hour: hour) else {
            return NotificationDecision(allowed: false, reason: "免打扰时段（\(policy.quietHours.startHour):00–\(policy.quietHours.endHour):00）")
        }
        let sameTopic = history.filter { $0.episodeKey == candidate.episodeKey }
        if sameTopic.count >= policy.maxSameTopicNotifications,
           let last = sameTopic.map(\.at).max(),
           now.timeIntervalSince(last) < Double(policy.cooldownHours) * 3_600 {
            return NotificationDecision(allowed: false, reason: "同一话题 \(policy.cooldownHours)h 内已提醒过（去重）")
        }
        let todayCount = history.filter { calendar.isDate($0.at, inSameDayAs: now) }.count
        guard todayCount < policy.maxDailyNotifications else {
            return NotificationDecision(allowed: false, reason: "今日推送已达上限 \(policy.maxDailyNotifications) 条")
        }
        return NotificationDecision(allowed: true, reason: "P0 且需行动、证据充分、非免打扰、未重复")
    }
}

// MARK: - Episode（核心工作单元）

/// Episode 生命周期。Reopened 必须存在（已解决的事情可能复活）。
public enum EpisodeState: String, Codable, Sendable, CaseIterable {
    case detected, evaluating, material, surfaced, acknowledged, monitoring, resolved
    case dismissed, expired, escalated, reopened

    public var isTerminal: Bool {
        switch self {
        case .resolved, .dismissed, .expired: return true
        default: return false
        }
    }

    /// 合法迁移（状态机可测；杜绝任意跳转）。
    public func canTransition(to next: EpisodeState) -> Bool {
        switch (self, next) {
        case (.detected, .evaluating), (.detected, .expired):
            return true
        case (.evaluating, .material), (.evaluating, .dismissed), (.evaluating, .expired):
            return true
        case (.material, .surfaced), (.material, .monitoring), (.material, .dismissed):
            return true
        case (.surfaced, .acknowledged), (.surfaced, .dismissed), (.surfaced, .expired):
            return true
        case (.acknowledged, .monitoring), (.acknowledged, .resolved):
            return true
        case (.monitoring, .resolved), (.monitoring, .escalated), (.monitoring, .expired):
            return true
        case (.escalated, .surfaced), (.escalated, .resolved):
            return true
        case (.resolved, .reopened), (.dismissed, .reopened), (.expired, .reopened):
            return true
        case (.reopened, .evaluating), (.reopened, .material):
            return true
        default:
            return false
        }
    }
}

public struct FinancialEpisode: Hashable, Sendable {
    public let id: String
    /// 去重键（同一话题的 Episode 合并，避免重复打扰）。
    public let key: String
    public let title: String
    public var state: EpisodeState
    public var priority: PriorityLevel
    public var updates: Int
    public let openedAt: Date
    public var lastTransitionAt: Date

    public init(
        id: String = UUID().uuidString, key: String, title: String,
        state: EpisodeState, priority: PriorityLevel, updates: Int = 0,
        openedAt: Date, lastTransitionAt: Date
    ) {
        self.id = id
        self.key = key
        self.title = title
        self.state = state
        self.priority = priority
        self.updates = updates
        self.openedAt = openedAt
        self.lastTransitionAt = lastTransitionAt
    }

    /// 状态迁移；非法迁移返回 false 且不改变状态（Fail Closed）。
    @discardableResult
    public mutating func transition(to next: EpisodeState, at date: Date) -> Bool {
        guard state.canTransition(to: next) else { return false }
        state = next
        updates += 1
        lastTransitionAt = date
        return true
    }
}

// MARK: - Work Item（Work Queue ≠ Todo App）

public enum WorkItemStatus: String, Codable, Sendable, CaseIterable {
    case created, presented, viewed, accepted, completed, dismissed, expired, superseded
}

// MARK: - Control Tower

public struct InterventionPlan: Hashable, Sendable {
    public let candidate: IntelligenceCandidate
    public let channel: InterventionType
    public let priority: PriorityLevel
    public let reason: String

    public init(candidate: IntelligenceCandidate, channel: InterventionType, priority: PriorityLevel, reason: String) {
        self.candidate = candidate
        self.channel = channel
        self.priority = priority
        self.reason = reason
    }
}

public struct ControlTowerResult: Hashable, Sendable {
    public let trigger: ControlTowerTrigger
    public let status: RuntimeStatus
    /// 全部候选（含被静默的）：Silent 也必须留档。
    public let candidates: [IntelligenceCandidate]
    /// 需要展示的（已过预算与通知门槛）。
    public let plans: [InterventionPlan]
    public let decisions: [PriorityDecisionRecord]
    public let attentionConsumed: Int
    /// 无值得打扰之事时的明确结论（Negative Assurance）。
    public let noActionHeadline: String?
}

public enum ControlTower {
    public static let policyVersion = "control-tower-v1"

    /// 一轮评估：候选 → 仲裁 → 注意力预算 → 通知门槛 → 干预计划。
    /// 纯只读 + 纯确定性（同一输入同一输出，可重放）。
    public static func evaluate(
        trigger: ControlTowerTrigger,
        candidates: [IntelligenceCandidate],
        budget: AttentionBudget,
        notificationHistory: [(episodeKey: String, at: Date)],
        notificationPolicy: NotificationPolicy = NotificationPolicy(),
        now: Date,
        calendar: Calendar = .current
    ) -> ControlTowerResult {
        // 1) 过期候选直接剔除
        let live = candidates.filter { candidate in
            guard let expires = candidate.expiresAt else { return true }
            return expires > now
        }

        // 2) 仲裁：优先级为主序，同优先级按 score
        let ranked = live.sorted { lhs, rhs in
            if lhs.priority != rhs.priority { return lhs.priority < rhs.priority }
            return lhs.score > rhs.score
        }

        var decisions: [PriorityDecisionRecord] = []
        var plans: [InterventionPlan] = []
        var mutableBudget = budget

        for (index, candidate) in ranked.enumerated() {
            let others = ranked.filter { $0.id != candidate.id }.map(\.title)
            let selected = mutableBudget.consume(for: candidate.priority)

            // 通道判定：预算耗尽 → Silent（不是丢弃，仍留档）
            var channel = candidate.priority.defaultChannel
            var reason = "\(candidate.priority.rawValue) 默认通道"
            if !selected {
                channel = .silent
                reason = "今日注意力预算已用完（\(budget.dailyLimit) 条），改为静默留档"
            } else if channel == .urgentAlert {
                let gate = NotificationGate.canPush(
                    candidate, policy: notificationPolicy, history: notificationHistory,
                    now: now, calendar: calendar
                )
                if !gate.allowed {
                    channel = .insight
                    reason = "推送门槛未过（\(gate.reason)）：降级为应用内展示"
                } else {
                    reason = gate.reason
                }
            }

            decisions.append(PriorityDecisionRecord(
                candidateID: candidate.id, rank: index + 1, score: candidate.score,
                competingCandidates: others, selectedReason: reason,
                policyVersion: policyVersion, createdAt: now
            ))
            plans.append(InterventionPlan(candidate: candidate, channel: channel,
                                          priority: candidate.priority, reason: reason))
        }

        let surfaced = plans.filter { $0.channel != .silent }
        return ControlTowerResult(
            trigger: trigger,
            status: surfaced.isEmpty ? .idle : .waitingForUser,
            candidates: ranked,
            plans: plans,
            decisions: decisions,
            attentionConsumed: mutableBudget.consumed - budget.consumed,
            noActionHeadline: surfaced.isEmpty ? "目前没有需要你处理的重要财务问题。" : nil
        )
    }

    /// Silent Correctness（Release Gate ≥99%）：不该打扰的事情确实没有打扰。
    public static func silentCorrectness(_ result: ControlTowerResult) -> Double {
        guard !result.candidates.isEmpty else { return 1 }
        let nonActionable = result.candidates.filter { !$0.requiresAction || $0.priority == .p4 }
        guard !nonActionable.isEmpty else { return 1 }
        let keptSilent = nonActionable.filter { candidate in
            result.plans.first { $0.candidate.id == candidate.id }?.channel == .silent
        }
        return Double(keptSilent.count) / Double(nonActionable.count)
    }
}
