import Foundation
import YuzhangDomain
import YuzhangShared

// S1 第 4 步（docs/37 §五）：**动作编排器**——把执行器与信封状态机接起来。
//
// 顺序严格按四段分离：
//   授权（人点）→ 执行（确定性执行器）→ 验证（读回）→ 完成；完成后可撤销。
// 编排器只依赖 Domain 端口（ActionEnvelopeStoring），不碰 Data/AI —— 便于测试与替换。

public enum ActionRunnerError: Error, Equatable, Sendable {
    case notFound(ActionEnvelopeID)
    /// 还没授权就执行（INV-08：Recommendation ≠ Authorization）。
    case notAuthorized(currentState: EnvelopeState)
    /// 想撤销但还没 verified（只有"真的办成了"才有东西可撤）。
    case notVerified(currentState: EnvelopeState)
    /// 该能力没有注册执行器（未知能力不能静默成功）。
    case executorMissing(ActionCapability)
    /// 信封里没有撤销数据（执行时没存 → 不能假装能撤销）。
    case missingUndoData
    /// 撤销执行了，但读回不一致（INV-22：撤销失败必须显式告知，不能报"已撤销"）。
    case undoVerificationFailed(String)
}

public struct ActionRunStep: Sendable, Equatable {
    public let envelope: ActionEnvelope
    /// 本步执行器的结论（propose/authorize 为 nil；execute 为 executed；verify 后为 verified）。
    public let outcome: ActionExecutionOutcome?

    public init(envelope: ActionEnvelope, outcome: ActionExecutionOutcome?) {
        self.envelope = envelope
        self.outcome = outcome
    }
}

/// 授权分级策略（S2，PRD v3 §六 / 冻结自主模型）。
///
/// 决定某个动作能否**无人确认**自动执行（L3）。默认实现全部要求确认——
/// S2 只把"低风险且可撤销"的分类动作作为可选项，其余仍在人的手上。
public protocol ActionAutonomyPolicy: Sendable {
    func allowsAutomaticExecution(capability: ActionCapability, impact: ActionImpact) -> Bool
}

/// 默认：一切需要确认（S1 行为，永远不会更激进）。
public struct ConfirmAllActionsPolicy: ActionAutonomyPolicy {
    public init() {}
    public func allowsAutomaticExecution(capability: ActionCapability, impact: ActionImpact) -> Bool {
        false
    }
}

public struct ActionEnvelopeRunner: Sendable {
    private let store: any ActionEnvelopeStoring
    private let registry: ActionExecutorRegistry
    private let autonomy: any ActionAutonomyPolicy

    public init(
        store: any ActionEnvelopeStoring,
        registry: ActionExecutorRegistry,
        autonomy: any ActionAutonomyPolicy = ConfirmAllActionsPolicy()
    ) {
        self.store = store
        self.registry = registry
        self.autonomy = autonomy
    }

    /// 记录提议（proposed）。幂等由 store 保证（同键同内容回到同一封）。
    @discardableResult
    public func propose(_ envelope: ActionEnvelope, actor: String = "agent") async throws -> ActionRunStep {
        let saved = try await store.proposeAction(envelope, actor: actor)
        return ActionRunStep(envelope: saved.envelope, outcome: nil)
    }

    /// 人确认之后：proposed → authorized。
    @discardableResult
    public func authorize(
        id: ActionEnvelopeID, at now: Date = Date(), actor: String = "user"
    ) async throws -> ActionRunStep {
        let updated = try await store.transitionActionEnvelope(
            id: id, to: .authorized, at: now, actor: actor, failureReason: nil, undoJSON: nil
        )
        return ActionRunStep(envelope: updated, outcome: nil)
    }

    /// 执行已授权的信封：authorized → executing →（执行）→ verify → verified/failed。
    ///
    /// 任一步失败都会把信封落到 failed 并**带原因**；不会出现"执行一半还显示成功"。
    @discardableResult
    public func executeAuthorized(
        id: ActionEnvelopeID, at now: Date = Date(), actor: String = "runtime"
    ) async throws -> ActionRunStep {
        guard let envelope = try await store.fetchActionEnvelope(id: id) else {
            throw ActionRunnerError.notFound(id)
        }
        guard envelope.state == .authorized else {
            throw ActionRunnerError.notAuthorized(currentState: envelope.state)
        }
        guard let executor = registry.executor(for: envelope.capability) else {
            throw ActionRunnerError.executorMissing(envelope.capability)
        }
        _ = try await store.transitionActionEnvelope(
            id: id, to: .executing, at: now, actor: actor, failureReason: nil, undoJSON: nil
        )
        let executed: ActionExecutionOutcome
        do {
            executed = try await executor.execute(payloadJSON: envelope.payloadJSON, envelopeID: id)
        } catch {
            let failed = try await store.transitionActionEnvelope(
                id: id, to: .failed, at: now, actor: actor,
                failureReason: "执行失败：\(error)", undoJSON: nil
            )
            return ActionRunStep(envelope: failed, outcome: .failed(reason: "执行失败：\(error)"))
        }
        if executed.status == .failed {
            let reason = executed.failureReason ?? "执行未完成"
            let failed = try await store.transitionActionEnvelope(
                id: id, to: .failed, at: now, actor: actor, failureReason: reason, undoJSON: nil
            )
            return ActionRunStep(envelope: failed, outcome: executed)
        }
        // **审计 P0**：执行已生效 → 立即把撤销数据附到 executing 态信封上。
        // 原先 undoJSON 只在 .verified 时写入——进程在"副作用已发生、读回未做"之间
        // 被杀，撤销数据永远丢失（结果未知且不可恢复 = 违反 Unknown ≠ Failed）。
        // 附加失败只记日志：verify 通过时 .verified 迁移仍会写入，最坏退回旧窗口。
        if let undoJSON = executed.undoJSON {
            do {
                try await store.attachActionEnvelopeUndoJSON(
                    id: id, undoJSON: undoJSON, at: now
                )
            } catch {
                YuzhangLog.warning("撤销数据附加失败（\(error)）——继续读回校验")
            }
        }
        // 四段分离：executed ≠ verified，必须独立读回。
        let verified: ActionExecutionOutcome
        do {
            verified = try await executor.verify(payloadJSON: envelope.payloadJSON, envelopeID: id)
        } catch {
            // **审计 P0**：读回异常 = 结果未知，不是失败——如实说明并保留撤销数据
            // （transitioning 的 `undoJSON ?? self.undoJSON` 会保留刚附加的数据）。
            let reason = "读回校验异常：结果未知——改动可能已生效，可尝试撤销或手动核对。\(error)"
            let failed = try await store.transitionActionEnvelope(
                id: id, to: .failed, at: now, actor: actor,
                failureReason: reason, undoJSON: executed.undoJSON
            )
            return ActionRunStep(envelope: failed, outcome: .failed(reason: reason))
        }
        if verified.status == .verified {
            let done = try await store.transitionActionEnvelope(
                id: id, to: .verified, at: now, actor: actor,
                failureReason: nil, undoJSON: executed.undoJSON
            )
            return ActionRunStep(envelope: done, outcome: verified)
        }
        // 读回不一致（半生效等）：同样保留撤销数据——用户可回退到执行前状态。
        let reason = verified.failureReason ?? "读回校验未通过"
        // 半生效状态更要保留撤销数据（用户可回退到执行前）。
        let failed = try await store.transitionActionEnvelope(
            id: id, to: .failed, at: now, actor: actor,
            failureReason: reason, undoJSON: executed.undoJSON
        )
        return ActionRunStep(envelope: failed, outcome: verified)
    }

    /// 若授权策略允许：自动 authorize（actor = policy:auto）→ 执行 → 验证。
    /// 返回 nil = 策略不允许（调用方应把决策卡展示给人）。**自动执行同样留审计、可撤销。**
    ///
    /// 安全闸（双保险）：`movesMoney` 的能力**永远**不自动执行——即使策略写错。
    @discardableResult
    public func autoExecuteIfAllowed(
        id: ActionEnvelopeID, at now: Date = Date(), stats: ActionOutcomeStats? = nil
    ) async throws -> ActionRunStep? {
        guard let envelope = try await store.fetchActionEnvelope(id: id) else {
            throw ActionRunnerError.notFound(id)
        }
        guard envelope.state == .proposed else {
            throw ActionRunnerError.notAuthorized(currentState: envelope.state)
        }
        guard !envelope.capability.movesMoney else { return nil }
        // S3：结果回流 —— 该能力如果撤销/失败率偏高，先退回逐次确认（原因由 advice 携带）。
        if let stats, stats.autonomyAdvice(for: envelope.capability) != .keep {
            return nil
        }
        guard autonomy.allowsAutomaticExecution(
            capability: envelope.capability, impact: envelope.impact
        ) else { return nil }
        _ = try await authorize(id: id, at: now, actor: "policy:auto")
        return try await executeAuthorized(id: id, at: now, actor: "policy:auto")
    }

    /// 用户选择"不做"：proposed → expired（留档，避免同一提议反复打扰）。
    @discardableResult
    public func dismiss(
        id: ActionEnvelopeID, at now: Date = Date(), actor: String = "user", reason: String = "用户选择不做"
    ) async throws -> ActionRunStep {
        guard let envelope = try await store.fetchActionEnvelope(id: id) else {
            throw ActionRunnerError.notFound(id)
        }
        guard envelope.state == .proposed else {
            // 已授权/已执行的不能"不做"：必须走撤销（否则会留下已执行却标 expired 的错账）
            throw ActionRunnerError.notAuthorized(currentState: envelope.state)
        }
        let expired = try await store.transitionActionEnvelope(
            id: id, to: .expired, at: now, actor: actor, failureReason: reason, undoJSON: nil
        )
        return ActionRunStep(envelope: expired, outcome: nil)
    }

    /// 撤销已完成的动作：verified → revoked（恢复执行前状态并读回确认）。
    @discardableResult
    public func undo(
        id: ActionEnvelopeID, at now: Date = Date(), actor: String = "user"
    ) async throws -> ActionRunStep {
        guard let envelope = try await store.fetchActionEnvelope(id: id) else {
            throw ActionRunnerError.notFound(id)
        }
        // **审计 P0**：结果未知（.failed 但带撤销数据）的动作必须有对账通道——
        // 否则"执行可能已生效、读回又失败"的动作永远无法恢复到执行前。
        // 守卫顺序：先认 .failed 态合法、再查撤销数据——这样"无撤销数据"报
        // missingUndoData（可行动），而不是笼统的 notVerified。
        guard envelope.state == .verified || envelope.state == .failed else {
            throw ActionRunnerError.notVerified(currentState: envelope.state)
        }
        guard let undoJSON = envelope.undoJSON else {
            throw ActionRunnerError.missingUndoData
        }
        guard let executor = registry.executor(for: envelope.capability) else {
            throw ActionRunnerError.executorMissing(envelope.capability)
        }
        let outcome = try await executor.undo(undoJSON: undoJSON, envelopeID: id)
        guard outcome.status == .verified else {
            // 撤销没恢复干净：**保持 verified**（别谎报 revoked），把失败如实抛出。
            throw ActionRunnerError.undoVerificationFailed(outcome.failureReason ?? "撤销未确认")
        }
        let revoked = try await store.transitionActionEnvelope(
            id: id, to: .revoked, at: now, actor: actor, failureReason: nil, undoJSON: nil
        )
        return ActionRunStep(envelope: revoked, outcome: outcome)
    }

    @discardableResult
    public func expireStale(olderThan seconds: TimeInterval, now: Date = Date()) async throws -> Int {
        try await store.expireStaleActionEnvelopes(olderThan: seconds, now: now)
    }
}
