import Foundation
import CryptoKit
import YuzhangDomain
import YuzhangTrust
import YuzhangShared

// ActionKernel v0（docs/01 §2 L6，冻结原则）：
// Recommendation ≠ Authorization ≠ Execution ≠ Verification 四段物理隔离。
// P0 只允许「本地可验证动作」；任何 proof 检查失败 → 拒绝执行，绝不降级（INV-08）。
// Unknown Outcome 是一等状态：失败/超时不等于完成（INV-09/10），可安全重试（幂等键）。

public enum ActionType: String, Codable, Sendable, CaseIterable {
    // P0 十类（冻结，206356–206371）：v0 实现本地可验证的两类，其余随 Phase 5 扩展
    case createGoal
    case createReminder
    case createTransaction
    case updateMemory
    case scheduleReview
    case updateBudget
    case prepareTransfer
    case preparePayment
    case prepareSubscriptionCancellation
    case createPlan

    /// 每类动作的执行承载（规格 10 类都有明确归属，不存在"悬空动作"）。
    public var executionCarrier: String {
        switch self {
        case .createGoal, .createReminder, .scheduleReview:
            return "ActionKernel（本地可验证）"
        case .updateBudget, .updateMemory:
            return "ActionKernel（经端口写入，写入前过 Learning Firewall / 预算口径）"
        case .createTransaction:
            return "记账管线（NL → Draft → 确认卡）；动作本身只产生草稿，绝不直接落账"
        case .createPlan:
            return "PlanningEngine（按需计算里程碑，纯派生不落库）"
        case .prepareTransfer, .preparePayment, .prepareSubscriptionCancellation:
            return "ActionPreparer（只准备，不执行；需显式确认 + 更高授权）"
        }
    }

    /// 是否已有可自主执行的通道（prepare* 有了准备通道、createTransaction 有了管线承载，均算）。
    public var isImplemented: Bool { true }
}

public enum ActionOutcomeStatus: String, Codable, Sendable {
    case rejected        // 授权未通过，未执行
    case completed       // 已执行且验证通过
    case failed          // 明确失败
    case unknownOutcome  // 结果未知（超时/中断）——绝不冒充 completed
}

public struct ActionOutcome: Sendable {
    public let status: ActionOutcomeStatus
    public let reason: String
    /// 创建成功的对象 ID（如 GoalID），供 UI 跳转。
    public let createdObjectID: String?

    public init(status: ActionOutcomeStatus, reason: String, createdObjectID: String? = nil) {
        self.status = status
        self.reason = reason
        self.createdObjectID = createdObjectID
    }
}

/// 动作请求：CreateGoal 的参数内嵌；幂等键由调用方给（同一动作重试复用同一键）。
public struct CreateGoalAction: Sendable {
    public let actionID: ActionID
    public let idempotencyKey: IdempotencyKey
    public let name: String
    public let targetMinor: Int64
    public let currency: CurrencyCode
    public let deadline: Date?

    public init(actionID: ActionID = ActionID(), idempotencyKey: IdempotencyKey, name: String, targetMinor: Int64, currency: CurrencyCode, deadline: Date?) {
        self.actionID = actionID
        self.idempotencyKey = idempotencyKey
        self.name = name
        self.targetMinor = targetMinor
        self.currency = currency
        self.deadline = deadline
    }

    /// **内容派生**的建目标动作（幂等靠它）。
    ///
    /// 为什么需要这个工厂：`ActionKernel.perform` 去重靠 `GoalID(action.actionID)`，
    /// 而 `actionID` 的默认值是**每次新 UUID**。若调用方按默认值构造，双击同一句话
    /// 就会建出两个目标——幂等形同虚设（`idempotencyKey` 字段在 `perform` 里根本没用上）。
    ///
    /// 这里把 actionID 绑到**内容**（名字 + 金额 + 120 秒时间桶）：
    ///   · 同一句话在两分钟内重复提交 → 同一个 actionID → 同一个目标 ID → 幂等命中；
    ///   · 两分钟后再说一次，或换名字/金额 → 新目标（用户确实想再建一个）。
    /// 与账本记录的幂等键同一口径（120 秒桶）。
    public static func contentDerived(
        name: String,
        targetMinor: Int64,
        currency: CurrencyCode,
        deadline: Date?,
        reference: Date,
        bucketSeconds: TimeInterval = 120
    ) -> CreateGoalAction {
        let bucket = Int(reference.timeIntervalSince1970 / bucketSeconds)
        let payload = "goal|\(name)|\(targetMinor)|\(bucket)"
        var bytes = Array(SHA256.hash(data: Data(payload.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50   // UUID v5 位
        bytes[8] = (bytes[8] & 0x3F) | 0x80   // RFC 4122 变体位
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let uuid = UUID(uuidString:
            "\(hex.prefix(8))-\(hex.dropFirst(8).prefix(4))-\(hex.dropFirst(12).prefix(4))"
            + "-\(hex.dropFirst(16).prefix(4))-\(hex.dropFirst(20))"
        )!
        return CreateGoalAction(
            actionID: ActionID(uuid),
            idempotencyKey: IdempotencyKey("goal-\(hex)"),
            name: name, targetMinor: targetMinor, currency: currency, deadline: deadline
        )
    }
}

/// 提醒调度端口（App 层用 UNUserNotificationCenter 实现；测试用 Mock）。
public protocol ReminderSchedulingPort: Sendable {
    func schedule(title: String, at: Date) async throws -> String
}

public final class ActionKernel: Sendable {
    public let goals: any GoalsPort
    public let reminders: (any ReminderSchedulingPort)?
    /// updateMemory / updateBudget 的写入通道（可选：未注入则对应动作不可用）。
    public let memory: (any MemoryWritingPort)?
    public let budget: (any BudgetSettingPort)?
    public let clock: YuzhangClock

    public init(
        goals: any GoalsPort, reminders: (any ReminderSchedulingPort)?, clock: YuzhangClock,
        memory: (any MemoryWritingPort)? = nil, budget: (any BudgetSettingPort)? = nil
    ) {
        self.goals = goals
        self.reminders = reminders
        self.memory = memory
        self.budget = budget
        self.clock = clock
    }

    // MARK: - CreateGoal（Authorization → Execute → Verify）

    public func perform(_ action: CreateGoalAction, proof: AuthorizationProof) async -> ActionOutcome {
        // 授权门槛：任一检查为 false → 拒绝，绝不降级执行（INV-07/08）
        guard proof.isExecutionSafe else {
            return ActionOutcome(status: .rejected, reason: "授权未通过（\(proof.decision.rawValue)）")
        }
        guard action.targetMinor > 0 else {
            return ActionOutcome(status: .failed, reason: "目标金额必须大于 0")
        }

        let goal = GoalDefinition(
            id: GoalID(action.actionID.rawValue),
            name: action.name,
            targetMinor: action.targetMinor,
            currency: action.currency,
            deadline: action.deadline,
            createdAt: clock.now()
        )
        do {
            _ = try await goals.createGoal(goal)
        } catch {
            // 幂等命中（同 ID 已存在）按成功处理；其余为失败
            if let existing = try? await goals.findGoal(id: goal.id), existing.name == goal.name {
                return ActionOutcome(status: .completed, reason: "目标已存在（幂等命中）", createdObjectID: goal.id.rawValue.uuidString)
            }
            return ActionOutcome(status: .failed, reason: "写入失败: \(error)")
        }
        // Verify：读回确认才算 completed（Execution ≠ Completion，INV-09）
        guard let verified = try? await goals.findGoal(id: goal.id), verified.targetMinor == action.targetMinor else {
            return ActionOutcome(status: .unknownOutcome, reason: "写入后验证失败，结果未知")
        }
        return ActionOutcome(status: .completed, reason: "已创建并验证", createdObjectID: verified.id.rawValue.uuidString)
    }

    // MARK: - CreateReminder

    public func perform(title: String, at date: Date, proof: AuthorizationProof) async -> ActionOutcome {
        guard proof.isExecutionSafe else {
            return ActionOutcome(status: .rejected, reason: "授权未通过（\(proof.decision.rawValue)）")
        }
        guard let reminders else {
            return ActionOutcome(status: .failed, reason: "提醒调度不可用")
        }
        do {
            let id = try await reminders.schedule(title: title, at: date)
            return ActionOutcome(status: .completed, reason: "已创建提醒", createdObjectID: id)
        } catch {
            // 调度超时/中断 → 结果未知，不是完成（INV-10）；可携带同一幂等键安全重试
            return ActionOutcome(status: .unknownOutcome, reason: "调度结果未知: \(error)")
        }
    }
}

// MARK: - updateMemory / updateBudget / scheduleReview 执行器

/// 动作参数（幂等键由调用方给）。
public struct UpdateMemoryAction: Sendable {
    public let actionID: ActionID
    public let key: String
    public let value: String
    /// 用户亲口说的（免证据计数门槛，但受保护领域仍拦截）。
    public let isUserStated: Bool
    /// 真实观察证据数（非用户陈述时必须由调用方如实提供；
    /// 执行器**绝不代填**——伪造证据数通过防火墙等于绕过 Learning Firewall）。
    public let evidenceCount: Int
    public let observationCount: Int

    public init(actionID: ActionID = ActionID(), key: String, value: String,
                isUserStated: Bool, evidenceCount: Int = 1, observationCount: Int = 1) {
        self.actionID = actionID
        self.key = key
        self.value = value
        self.isUserStated = isUserStated
        self.evidenceCount = evidenceCount
        self.observationCount = observationCount
    }
}

public struct UpdateBudgetAction: Sendable {
    public let actionID: ActionID
    /// nil = 清除预算。
    public let monthlyMinor: Int64?

    public init(actionID: ActionID = ActionID(), monthlyMinor: Int64?) {
        self.actionID = actionID
        self.monthlyMinor = monthlyMinor
    }
}

extension ActionKernel {
    /// updateMemory：写入前必须过 Learning Firewall（用户陈述免计数门槛；
    /// 受保护领域（ledger./constitution./permission./policy.）永远不可写）。
    public func perform(_ action: UpdateMemoryAction, proof: AuthorizationProof) async -> ActionOutcome {
        guard proof.isExecutionSafe else {
            return ActionOutcome(status: .rejected, reason: "授权未通过（\(proof.decision.rawValue)）")
        }
        guard let memory else {
            return ActionOutcome(status: .failed, reason: "记忆写入通道不可用")
        }
        guard !action.key.isEmpty, !action.value.isEmpty else {
            return ActionOutcome(status: .failed, reason: "key/value 不能为空")
        }
        let candidate = LearningCandidate(
            key: action.key, value: action.value,
            kind: action.isUserStated ? .explicitPreference : .behavioralPattern,
            evidenceCount: action.isUserStated ? 1 : action.evidenceCount,
            observationCount: action.isUserStated ? 1 : action.observationCount,
            isUserStated: action.isUserStated,
            materialityMinor: action.isUserStated ? 0 : 100_000
        )
        let decision = LearningFirewall.evaluate(candidate)
        let (proposedItem, rejection) = LearningFirewall.toMemory(candidate, createdAt: clock.now())
        guard decision.accepted, let item = proposedItem else {
            return ActionOutcome(
                status: .rejected,
                reason: "未通过学习防火墙：" + decision.rejectedReasons.joined(separator: "；")
            )
        }
        do {
            try await memory.writeMemory(item)
            return ActionOutcome(status: .completed, reason: "已记入长期记忆", createdObjectID: item.id.rawValue.uuidString)
        } catch {
            return ActionOutcome(status: .failed, reason: "写入失败：\(error)")
        }
    }

    /// updateBudget：设置/清除月度预算（R3，需确认）。
    public func perform(_ action: UpdateBudgetAction, proof: AuthorizationProof) async -> ActionOutcome {
        guard proof.isExecutionSafe else {
            return ActionOutcome(status: .rejected, reason: "授权未通过（\(proof.decision.rawValue)）")
        }
        if let minor = action.monthlyMinor, minor <= 0 {
            return ActionOutcome(status: .failed, reason: "预算必须大于 0（清除请传 nil）")
        }
        guard let budget else {
            return ActionOutcome(status: .failed, reason: "预算写入通道不可用")
        }
        do {
            try await budget.setMonthlyBudget(minor: action.monthlyMinor)
            // Verify：读回确认（Execution ≠ Completion，INV-09）
            let verified = try await budget.monthlyBudget()
            guard verified == action.monthlyMinor else {
                return ActionOutcome(status: .unknownOutcome, reason: "写后读回不一致，结果未知")
            }
            return ActionOutcome(status: .completed, reason: action.monthlyMinor == nil ? "已清除预算" : "已设置月度预算")
        } catch {
            return ActionOutcome(status: .failed, reason: "写入失败：\(error)")
        }
    }

    /// scheduleReview：安排一次财务回顾（复用提醒通道）。
    public func performReview(title: String, at date: Date, proof: AuthorizationProof) async -> ActionOutcome {
        guard proof.isExecutionSafe else {
            return ActionOutcome(status: .rejected, reason: "授权未通过（\(proof.decision.rawValue)）")
        }
        guard let reminders else {
            return ActionOutcome(status: .failed, reason: "提醒调度不可用")
        }
        do {
            let id = try await reminders.schedule(title: "回顾：\(title)", at: date)
            return ActionOutcome(status: .completed, reason: "已安排回顾", createdObjectID: id)
        } catch {
            return ActionOutcome(status: .unknownOutcome, reason: "调度结果未知：\(error)")
        }
    }
}

/// 测试/预览用：总是通过或总是拒绝的授权。
public extension AuthorizationProof {
    static func approved(actionID: ActionID, principal: PrincipalID = PrincipalID("user")) -> AuthorizationProof {
        AuthorizationProof(
            actionID: actionID, principalID: principal, permissionID: "p0",
            scopeMatched: true, constraintsMatched: true, amountWithinLimit: true,
            timeWithinLimit: true, policyVersion: "policy-v1",
            decision: .authorized
        )
    }

    static func denied(actionID: ActionID, principal: PrincipalID = PrincipalID("user")) -> AuthorizationProof {
        AuthorizationProof(
            actionID: actionID, principalID: principal, permissionID: "p0",
            scopeMatched: false, constraintsMatched: true, amountWithinLimit: true,
            timeWithinLimit: true, policyVersion: "policy-v1",
            decision: .denied
        )
    }
}
