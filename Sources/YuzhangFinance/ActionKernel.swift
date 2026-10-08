import Foundation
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

    /// v0 已实现执行通道的类型。
    public var isImplemented: Bool {
        switch self {
        case .createGoal, .createReminder: return true
        default: return false
        }
    }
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
}

/// 提醒调度端口（App 层用 UNUserNotificationCenter 实现；测试用 Mock）。
public protocol ReminderSchedulingPort: Sendable {
    func schedule(title: String, at: Date) async throws -> String
}

public final class ActionKernel: Sendable {
    public let goals: any GoalsPort
    public let reminders: (any ReminderSchedulingPort)?
    public let clock: YuzhangClock

    public init(goals: any GoalsPort, reminders: (any ReminderSchedulingPort)?, clock: YuzhangClock) {
        self.goals = goals
        self.reminders = reminders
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
