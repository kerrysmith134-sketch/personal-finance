import Foundation
import YuzhangDomain
import YuzhangTrust
import YuzhangShared

// Action 三段式验证 + 对账 + 预算（docs/13 §1.10 缺口）。
// 冻结原则：
//   - Recommendation ≠ Authorization ≠ Execution ≠ Verification（四段物理隔离）
//   - 三级验证：L1 传输（API 成功）→ L2 域（目标系统状态）→ L3 财务（账本/状态符合预期经济效果）
//     只有 L1+L2+L3（或明确 NotApplicable）都满足才算 completed；否则禁止说「已完成」
//   - Unknown ≠ Failed（INV-10）：结果未知必须走对账，重试复用同一幂等键
//   - Action Budget 与 Attention Budget 分离

// MARK: - 风险与预算

public extension ActionType {
    /// 风险等级（R0 只读 … R5 高不可逆）。
    var risk: RiskLevel {
        switch self {
        case .scheduleReview, .updateMemory: return .r1        // 本地可逆
        case .createGoal, .createPlan: return .r2              // 本地影响状态
        case .createReminder: return .r1
        // 预算调整按冻结的自主分级属「需确认」，且是金融状态的变更 → R3
        case .updateBudget, .createTransaction: return .r3
        case .prepareTransfer, .preparePayment, .prepareSubscriptionCancellation: return .r4  // 外部副作用准备
        }
    }

    /// 是否允许自动执行。R3 起属「需确认的变更」（冻结自主分级：预算调整/记账 = 需确认），
    /// 只有 R0-R2（本地可逆、本地影响状态）才可自动执行；毕业后由 AutonomyPolicy 提升。
    var isExecutableAutomatically: Bool { risk <= .r2 }

    /// 是否能产出「已备好的动作提案」（prepare* 仅到此为止）。
    var isPreparable: Bool { risk == .r4 }

    /// 是否存在可验证的财务效果（决定 L3 阶段是否 NotApplicable）。
    var hasFinancialEffect: Bool {
        switch self {
        case .createGoal, .updateBudget, .createPlan, .createTransaction,
             .prepareTransfer, .preparePayment, .prepareSubscriptionCancellation:
            return true
        case .scheduleReview, .updateMemory, .createReminder:
            return false
        }
    }
}

/// Action 预算：低风险 ≤5/天、金融变更 ≤2/天、高风险默认 0（除非显式确认）。
/// 与 Attention Budget 分离（spec 190251）。
public struct ActionBudget: Sendable {
    public let lowRiskPerDay: Int
    public let financialPerDay: Int
    public let highRiskPerDay: Int
    public private(set) var lowRiskUsed: Int
    public private(set) var financialUsed: Int
    public private(set) var highRiskUsed: Int

    public init(lowRiskPerDay: Int = 5, financialPerDay: Int = 2, highRiskPerDay: Int = 0,
                lowRiskUsed: Int = 0, financialUsed: Int = 0, highRiskUsed: Int = 0) {
        self.lowRiskPerDay = lowRiskPerDay
        self.financialPerDay = financialPerDay
        self.highRiskPerDay = highRiskPerDay
        self.lowRiskUsed = lowRiskUsed
        self.financialUsed = financialUsed
        self.highRiskUsed = highRiskUsed
    }

    public static func from(_ registry: PolicyRegistry) -> ActionBudget {
        ActionBudget(
            lowRiskPerDay: registry.int(.actionLowRiskPerDay),
            financialPerDay: registry.int(.actionFinancialPerDay)
        )
    }

    public enum Decision: Equatable, Sendable {
        case allowed
        case denied(reason: String)
    }

    /// 三类预算分别计数：低风险（R0-R2 无财务效果）、金融变更（R3 且有财务效果）、高风险（R4+）。
    public func canPropose(_ type: ActionType) -> Decision {
        if type.risk >= .r4 {
            return highRiskUsed < highRiskPerDay
                ? .allowed
                : .denied(reason: "高风险动作默认不允许自动准备（需显式确认）")
        }
        if type.hasFinancialEffect && type.risk == .r3 {
            return financialUsed < financialPerDay
                ? .allowed
                : .denied(reason: "今日金融变更已达上限 \(financialPerDay) 条")
        }
        return lowRiskUsed < lowRiskPerDay
            ? .allowed
            : .denied(reason: "今日低风险动作已达上限 \(lowRiskPerDay) 条")
    }

    @discardableResult
    public mutating func consume(_ type: ActionType) -> Bool {
        switch canPropose(type) {
        case .denied: return false
        case .allowed:
            if type.risk >= .r4 { highRiskUsed += 1 }
            else if type.hasFinancialEffect && type.risk == .r3 { financialUsed += 1 }
            else { lowRiskUsed += 1 }
            return true
        }
    }
}

// MARK: - 三段式验证

public enum VerificationStage: String, Codable, Sendable, CaseIterable {
    case transport   // L1：API/框架调用成功
    case domain      // L2：目标系统状态确实变了
    case financial   // L3：账本/财务状态符合预期经济效果
}

public enum StageVerification: Equatable, Sendable {
    case passed(evidence: String)
    case failed(reason: String)
    case notApplicable(reason: String)
    /// 无法确认（超时/中断）——不是成功。
    case unknown(reason: String)

    public var isSatisfied: Bool {
        switch self {
        case .passed, .notApplicable: return true
        case .failed, .unknown: return false
        }
    }
}

/// 动作验证结果：只有全部阶段 satisfied 才允许标记 completed（False Completion = 0）。
public struct ActionVerification: Equatable, Sendable {
    public let actionID: ActionID
    public let stages: [VerificationStage: StageVerification]

    public init(actionID: ActionID, stages: [VerificationStage: StageVerification]) {
        self.actionID = actionID
        self.stages = stages
    }

    public var isComplete: Bool { stages.values.allSatisfy(\.isSatisfied) }

    public var failedStages: [VerificationStage] {
        VerificationStage.allCases.filter { stages[$0]?.isSatisfied == false }
    }

    /// 是否有阶段处于 unknown（→ 应转对账而不是失败）。
    public var hasUnknown: Bool {
        stages.values.contains { if case .unknown = $0 { return true }; return false }
    }
}

public enum ActionVerifier {
    /// 由各执行器返回的三段结果汇总验证结论。
    /// 缺阶段视为未验证（Fail Closed）：不能因为「没查」而算完成。
    public static func verify(
        actionID: ActionID,
        transport: StageVerification,
        domain: StageVerification,
        financial: StageVerification
    ) -> ActionVerification {
        ActionVerification(actionID: actionID, stages: [
            .transport: transport, .domain: domain, .financial: financial,
        ])
    }

    /// 无财务效果的动作：L3 显式 NotApplicable（而不是"跳过"）。
    public static func verifyNonFinancial(
        actionID: ActionID, transport: StageVerification, domain: StageVerification
    ) -> ActionVerification {
        verify(actionID: actionID, transport: transport, domain: domain,
               financial: .notApplicable(reason: "该动作不产生财务效果"))
    }
}

// MARK: - 对账（Unknown → Reconciliation）

public enum ReconciliationResult: Equatable, Sendable {
    case confirmedSucceeded(evidence: String)
    case confirmedFailed(reason: String)
    /// 仍无法确认：保持 unknown，不得改判为成功或失败。
    case stillUnknown(reason: String)
}

public enum Reconciler {
    /// 对结果未知的动作做对账：先看目标系统里有没有副作用，再决定。
    /// `probe` 由各端口提供（例：查目标是否存在、查是否已扣费）。
    public static func reconcile(
        actionID: ActionID,
        probe: () async -> ReconciliationProbe,
        maxAttempts: Int = 3
    ) async -> ReconciliationResult {
        _ = actionID
        var lastReason = "未获得可判定的证据"
        for _ in 0..<max(1, maxAttempts) {
            switch await probe() {
            case .effectPresent(let evidence):
                return .confirmedSucceeded(evidence: evidence)
            case .effectAbsent(let reason):
                // 一次「没看到」不足以判定失败（可能尚未落库）→ 继续尝试
                lastReason = reason
            case .indeterminate(let reason):
                lastReason = reason
            }
        }
        return .stillUnknown(reason: "对账 \(maxAttempts) 次仍未确认：\(lastReason)")
    }
}

/// 对账探测结果。
public enum ReconciliationProbe: Equatable, Sendable {
    case effectPresent(evidence: String)
    case effectAbsent(reason: String)
    case indeterminate(reason: String)
}

// MARK: - 动作提案（prepare* 的终点：准备 ≠ 执行）

/// 外部副作用动作的准备结果。它**不是**执行：必须由用户显式确认后，走更高授权再执行。
public struct PreparedAction: Equatable, Sendable {
    public let actionID: ActionID
    public let type: ActionType
    /// 供用户核对的摘要（对手方、金额、时间）。金额用 minor units + 币种，不做浮点。
    public let summary: String
    public let amountMinor: Int64?
    public let currency: CurrencyCode?
    public let requiresExplicitConfirmation: Bool

    public init(actionID: ActionID, type: ActionType, summary: String,
                amountMinor: Int64?, currency: CurrencyCode?, requiresExplicitConfirmation: Bool = true) {
        self.actionID = actionID
        self.type = type
        self.summary = summary
        self.amountMinor = amountMinor
        self.currency = currency
        self.requiresExplicitConfirmation = requiresExplicitConfirmation
    }
}

public enum PrepareOutcome: Equatable, Sendable {
    case prepared(PreparedAction)
    case rejected(reason: String)
    /// 该类型不产生外部副作用准备（如本地动作应直接执行）。
    case notPreparable(reason: String)
}

public enum ActionPreparer {
    /// 只准备、不执行。R4 动作到此为止；executeTransfer/executePayment 不在本 Kernel 暴露。
    public static func prepare(
        actionID: ActionID,
        type: ActionType,
        summary: String,
        amountMinor: Int64?,
        currency: CurrencyCode?,
        proof: AuthorizationProof
    ) -> PrepareOutcome {
        guard type.isPreparable else {
            return .notPreparable(reason: "\(type.rawValue) 不产生外部副作用准备")
        }
        guard proof.isExecutionSafe || proof.decision == .confirmationRequired else {
            return .rejected(reason: "授权未通过（\(proof.decision.rawValue)）")
        }
        return .prepared(PreparedAction(
            actionID: actionID, type: type, summary: summary,
            amountMinor: amountMinor, currency: currency
        ))
    }
}
