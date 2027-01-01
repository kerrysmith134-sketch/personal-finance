import Foundation

// 执行信封（Action Envelope）—— PRD v3（docs/36）S1 的核心领域对象。
//
// 为什么需要它：此前代理"只能查不能做"，Action 层散落在 AppModel 里、没有统一的
// 授权/验证/撤销语义。信封把"一次代理动作"变成**可校验的值 + 状态机**：
//
//   propose（提议 + 证据 + 影响预览）
//     → authorize（按能力/风险判断是否需要人确认；L0–L4）
//     → execute（确定性执行器；LLM 不碰账本 —— INV-02/03）
//     → verify（读回校验：传输/域/财务三段）
//     → verified / failed；verified 可 revoke（撤销）
//
// 产品级不变量：
//   INV-21 执行必有信封：任何代理写账本/改配置都必须来自一个 ActionEnvelope；
//   INV-22 撤销必达：verified 的信封必须能撤销，且撤销本身要留审计；
//   INV-10 Unknown ≠ Failed：执行结果未知只能标 expired/重试，不能谎报 verified。
//
// Domain 不依赖 Finance/Data：payload 与 undo 用**不透明 JSON 字符串**存在信封里，
// 由执行器按能力解码；这样"信封"是纯领域概念，不被具体动作类型污染。

public enum ActionEnvelopeError: Error, Equatable, Sendable {
    case intentRequired
    case evidenceRequired
    case previewRequired
    case idempotencyKeyRequired
    case payloadInvalid(String)
    /// 非法状态迁移（**必须抛错**，不能静默改状态）。
    case illegalTransition(from: EnvelopeState, to: EnvelopeState)
    /// failed 必须带原因（与 Unknown 区分：Unknown 是 expired，不是 failed）。
    case failureReasonRequired
}

public struct ActionEnvelopeID: Hashable, Codable, Sendable, Comparable {
    public let rawValue: UUID
    public init(_ rawValue: UUID = UUID()) { self.rawValue = rawValue }
    public var uuidString: String { rawValue.uuidString }
    public static func < (lhs: ActionEnvelopeID, rhs: ActionEnvelopeID) -> Bool {
        lhs.rawValue.uuidString < rhs.rawValue.uuidString
    }
}

/// 代理能做的动作类型（S1 只做**本地可验证、不动真钱**的动作）。
public enum ActionCapability: String, Codable, Sendable, CaseIterable {
    /// 批量改分类（把 N 笔未分类/错分类改为目标分类）。
    case categorizeBatch
    /// 调整某分类的月度预算。
    case budgetAdjust
    /// 把周期扣费标记为"用户已取消，等待验证消失"。
    case subscriptionMarkCancelled
    /// 建/改提醒。
    case reminderCreate
    /// 建目标。
    case goalCreate
    /// 冲销疑似重复记账。
    case duplicateRefund
    /// 补记漏掉的固定支出。
    case missingBillBackfill

    /// 是否动真钱（转账/支付/借贷）。**S1 一律 false**——这是类型级保证，
    /// 不是文档约定：将来要开真钱动作，必须同时改这里与授权/风控测试。
    public var movesMoney: Bool { false }

    /// 本阶段该能力能否"无需确认直接执行"。S1 一律 false（默认 L2：需要确认）。
    public var allowsAutoExecutionInS1: Bool { false }

    /// 人话名称（出现在决策卡/审计里，不能漏英文枚举名）。
    public var displayName: String {
        switch self {
        case .categorizeBatch: return "批量改分类"
        case .budgetAdjust: return "调整预算"
        case .subscriptionMarkCancelled: return "标记订阅已取消"
        case .reminderCreate: return "建提醒"
        case .goalCreate: return "建目标"
        case .duplicateRefund: return "冲销重复记账"
        case .missingBillBackfill: return "补记固定支出"
        }
    }
}

/// 证据引用：每个信封必须能回答"凭什么这么做"（INV-16）。
public struct EvidenceRef: Hashable, Codable, Sendable {
    public enum Kind: String, Codable, Sendable, CaseIterable {
        case transaction
        case memory
        case ledgerVersion
        case candidate
        case fact
    }

    public let kind: Kind
    /// 事实 id（交易 id/记忆 key/候选 id…）。用它可以在 UI 上点开看构成。
    public let id: String
    /// 人话摘要（"餐饮近 3 个月均超支 ¥120"）。
    public let label: String

    public init(kind: Kind, id: String, label: String) {
        self.kind = kind
        self.id = id
        self.label = label
    }
}

/// 影响预览：执行后会发生什么（决策卡的核心，不能只有一句话）。
public struct ActionImpact: Hashable, Codable, Sendable {
    /// 会被改动的对象数量（笔数/条目数）。
    public let affectedCount: Int
    /// 金额影响（分，可正可负；不动金额的动作填 0）。
    public let amountMinorDelta: Int64
    /// 人话摘要（含数字来源说明）。
    public let summary: String

    public init(affectedCount: Int, amountMinorDelta: Int64, summary: String) {
        self.affectedCount = affectedCount
        self.amountMinorDelta = amountMinorDelta
        self.summary = summary
    }
}

/// 信封状态机（docs/37 §三）。
public enum EnvelopeState: String, Codable, Sendable, CaseIterable {
    case proposed
    case authorized
    case executing
    case verified
    case failed
    case expired
    case revoked
    /// **待核对**：执行可能已生效，但没能读回确认（读回异常 / 读回不一致 / 进程中断）。
    ///
    /// 为什么不是 failed：failed 的语义是"没办成"；而这里改动可能已经落在账上。
    /// 把它标成失败，统计会算成失败率、可靠性报告会记成"没办成"、用户看到"失败"——
    /// 三处都在说谎（Unknown ≠ Failed）。待核对必须由人结案：
    /// 核对无误（读回通过 → verified）/ 确认未生效（→ failed）/ 撤销（→ revoked）。
    case needsReview

    /// 终态：不能再迁移（尤其不能"复活"）。
    public var isTerminal: Bool {
        switch self {
        case .failed, .expired, .revoked: return true
        case .proposed, .authorized, .executing, .verified, .needsReview: return false
        }
    }
}

/// 一次代理动作的完整记录（S1 的"执行信封"）。
public struct ActionEnvelope: Hashable, Codable, Sendable {
    public let id: ActionEnvelopeID
    public let capability: ActionCapability
    /// 代理的一句话意图（用于审计与决策卡标题）。
    public let intent: String
    public let evidence: [EvidenceRef]
    public let impact: ActionImpact
    /// 决策卡正文（人话，含数字来源标记）。
    public let previewText: String
    /// 授权时点的自主级别快照（rawValue；Domain 不依赖 Finance 的 AutonomyLevel 类型）。
    public let autonomyLevel: String
    /// 能力私有载荷（JSON；由执行器按 capability 解码）。
    public let payloadJSON: String
    /// 撤销所需的反向数据（JSON；执行成功后写入）。
    public let undoJSON: String?
    public let state: EnvelopeState
    public let idempotencyKey: String
    public let failureReason: String?
    public let createdAt: Date
    public let updatedAt: Date
    public let authorizedAt: Date?
    public let verifiedAt: Date?
    public let revokedAt: Date?

    /// 只有"已授权"可以进入执行（INV：授权过期/未授权一律不可执行）。
    public var canExecute: Bool { state == .authorized }

    /// 结果未知、等人核对（读回异常 / 读回不一致 / 进程中断后恢复）。
    public var needsUserReview: Bool { state == .needsReview }

    /// 能否撤销——**UI 与 runner 的唯一判据**：已验证，或待核对且带撤销数据。
    /// 没有撤销数据就没有可恢复的东西（待核对但无数据 → 只能人工核对）。
    public var canUndo: Bool {
        (state == .verified || state == .needsReview) && undoJSON != nil
    }

    /// 公开构造器：**仅供持久化层还原**（Data 层 decode 用）。
    /// 业务代码请走 `ActionEnvelope.propose(...)` 或 `ActionEnvelopeMachine.transition(...)`——
    /// 后者才会校验"有没有证据/能不能这么迁移"。
    public init(
        id: ActionEnvelopeID,
        capability: ActionCapability,
        intent: String,
        evidence: [EvidenceRef],
        impact: ActionImpact,
        previewText: String,
        autonomyLevel: String,
        payloadJSON: String,
        undoJSON: String?,
        state: EnvelopeState,
        idempotencyKey: String,
        failureReason: String?,
        createdAt: Date,
        updatedAt: Date,
        authorizedAt: Date?,
        verifiedAt: Date?,
        revokedAt: Date?
    ) {
        self.id = id
        self.capability = capability
        self.intent = intent
        self.evidence = evidence
        self.impact = impact
        self.previewText = previewText
        self.autonomyLevel = autonomyLevel
        self.payloadJSON = payloadJSON
        self.undoJSON = undoJSON
        self.state = state
        self.idempotencyKey = idempotencyKey
        self.failureReason = failureReason
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.authorizedAt = authorizedAt
        self.verifiedAt = verifiedAt
        self.revokedAt = revokedAt
    }

    /// 创建信封（proposed）。任何必填项缺失都**抛错**——代理不能凭感觉动用户的东西。
    public static func propose(
        id: ActionEnvelopeID = ActionEnvelopeID(),
        capability: ActionCapability,
        intent: String,
        evidence: [EvidenceRef],
        impact: ActionImpact,
        previewText: String,
        autonomyLevel: String,
        payloadJSON: String,
        idempotencyKey: String,
        at now: Date
    ) throws -> ActionEnvelope {
        guard !intent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ActionEnvelopeError.intentRequired
        }
        guard !evidence.isEmpty else { throw ActionEnvelopeError.evidenceRequired }
        guard !previewText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ActionEnvelopeError.previewRequired
        }
        guard !idempotencyKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ActionEnvelopeError.idempotencyKeyRequired
        }
        guard let payloadData = payloadJSON.data(using: .utf8),
              (try? JSONSerialization.jsonObject(with: payloadData)) != nil else {
            throw ActionEnvelopeError.payloadInvalid("payload 不是合法 JSON")
        }
        return ActionEnvelope(
            id: id, capability: capability, intent: intent, evidence: evidence, impact: impact,
            previewText: previewText, autonomyLevel: autonomyLevel, payloadJSON: payloadJSON,
            undoJSON: nil, state: .proposed, idempotencyKey: idempotencyKey, failureReason: nil,
            createdAt: now, updatedAt: now,
            authorizedAt: nil, verifiedAt: nil, revokedAt: nil
        )
    }

    /// 内部：产生一个新状态的信封（不改旧值，值语义）。
    func transitioning(
        to state: EnvelopeState, at now: Date,
        failureReason: String? = nil, undoJSON: String? = nil
    ) -> ActionEnvelope {
        ActionEnvelope(
            id: id, capability: capability, intent: intent, evidence: evidence, impact: impact,
            previewText: previewText, autonomyLevel: autonomyLevel, payloadJSON: payloadJSON,
            undoJSON: undoJSON ?? self.undoJSON, state: state, idempotencyKey: idempotencyKey,
            failureReason: failureReason ?? self.failureReason,
            createdAt: createdAt, updatedAt: now,
            authorizedAt: state == .authorized ? now : authorizedAt,
            verifiedAt: state == .verified ? now : verifiedAt,
            revokedAt: state == .revoked ? now : revokedAt
        )
    }
}

/// 信封状态机：**唯一**允许的迁移表（非法迁移抛错）。
public enum ActionEnvelopeMachine {
    /// 允许的迁移：proposed→authorized/expired；authorized→executing/expired；
    /// executing→verified/failed/**needsReview**（读回异常、读回不一致、进程中断恢复）；
    /// verified→revoked；
    /// failed→revoked 已**不再允许**（结果未知的一律在 needsReview；failed = 确实没生效，无可撤销）；
    /// needsReview→verified（核对无误且读回通过）/ failed（核对：未生效）/ revoked（撤销）。终态不再迁移。
    public static func canTransition(from: EnvelopeState, to next: EnvelopeState) -> Bool {
        switch (from, next) {
        case (.proposed, .authorized), (.proposed, .expired): return true
        case (.authorized, .executing), (.authorized, .expired): return true
        case (.executing, .verified), (.executing, .failed), (.executing, .needsReview): return true
        case (.verified, .revoked): return true
        case (.needsReview, .verified), (.needsReview, .failed), (.needsReview, .revoked): return true
        default: return false
        }
    }

    public static func transition(
        _ envelope: ActionEnvelope,
        to next: EnvelopeState,
        at now: Date,
        failureReason: String? = nil,
        undoJSON: String? = nil
    ) throws -> ActionEnvelope {
        guard canTransition(from: envelope.state, to: next) else {
            throw ActionEnvelopeError.illegalTransition(from: envelope.state, to: next)
        }
        // 失败与待核对都必须带原因：前者说清为什么没成，后者说清"什么未知"。
        if next == .failed || next == .needsReview {
            let reason = failureReason?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !reason.isEmpty else { throw ActionEnvelopeError.failureReasonRequired }
            return envelope.transitioning(
                to: next, at: now, failureReason: reason, undoJSON: undoJSON
            )
        }
        return envelope.transitioning(to: next, at: now, undoJSON: undoJSON)
    }
}


/// 一条动作审计（谁、何时、做了什么、结果/原因）。
///
/// 放在 Domain 而不是 Data：它是"代理动作台账"的领域概念，
/// 端口协议（ActionEnvelopeStoring）要返回它，而 Domain 不能依赖 Data。
public struct ActionAuditEntry: Hashable, Sendable {
    /// 状态机事件（EnvelopeState.rawValue：proposed/authorized/…）。
    public let event: String
    /// user / agent / runtime。
    public let actor: String
    public let detail: String?
    public let createdAt: Date

    public init(event: String, actor: String, detail: String?, createdAt: Date) {
        self.event = event
        self.actor = actor
        self.detail = detail
        self.createdAt = createdAt
    }
}

/// 执行信封的存储端口（Data 层实现；Finance 的 Runner 只依赖这个协议）。
public protocol ActionEnvelopeStoring: Sendable {
    func proposeAction(
        _ envelope: ActionEnvelope, actor: String
    ) async throws -> (envelope: ActionEnvelope, isNew: Bool)
    func fetchActionEnvelope(id: ActionEnvelopeID) async throws -> ActionEnvelope?
    func transitionActionEnvelope(
        id: ActionEnvelopeID, to next: EnvelopeState, at now: Date,
        actor: String, failureReason: String?, undoJSON: String?
    ) async throws -> ActionEnvelope
    @discardableResult
    func expireStaleActionEnvelopes(olderThan seconds: TimeInterval, now: Date) async throws -> Int
    func fetchActionAudit(envelopeID: ActionEnvelopeID) async throws -> [ActionAuditEntry]
    /// execute 成功后**立即**把撤销数据附到 executing 态信封上（无状态迁移）。
    /// 崩溃恢复的依据：executing + undoJSON = 副作用大概率已生效。
    func attachActionEnvelopeUndoJSON(
        id: ActionEnvelopeID, undoJSON: String, at now: Date
    ) async throws
}
