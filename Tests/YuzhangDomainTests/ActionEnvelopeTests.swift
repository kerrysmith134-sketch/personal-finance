import XCTest
import Foundation
@testable import YuzhangDomain

/// S1（docs/37）执行信封：**状态机与不变量**。
///
/// 执行信封是"代理动账本"的唯一通道（PRD v3 INV-21）：提议 → 授权 → 执行 → 验证，
/// 再加撤销与审计。这里先钉住最容易被写松的两件事：
/// 1) 只有**合法迁移**能发生（非法迁移抛错，绝不静默）；
/// 2) 没有证据/没有预览信封**建不出来**（代理不能"凭感觉"动用户的东西）。
final class ActionEnvelopeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeEnvelope(
        capability: ActionCapability = .budgetAdjust,
        evidence: [EvidenceRef] = [EvidenceRef(kind: .fact, id: "budget-3", label: "近 3 个月餐饮超预算")]
    ) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: capability,
            intent: "把餐饮预算从 ¥1,200 调到 ¥1,500",
            evidence: evidence,
            impact: ActionImpact(
                affectedCount: 1, amountMinorDelta: 30_000,
                summary: "餐饮预算 +¥300/月；本月可放心使用预计 -¥75"
            ),
            previewText: "把餐饮预算从 ¥1,200 调到 ¥1,500（依据：近 3 个月餐饮均超支 ¥120）",
            autonomyLevel: "confirm",
            payloadJSON: "{\"categoryID\":\"x\",\"monthlyMinor\":150000}",
            idempotencyKey: "budget-adjust-2026-11-dining",
            at: now
        )
    }

    // MARK: - 不变量：建不出来 / 建得出来

    func testEnvelopeRequiresEvidenceAndPreview() {
        XCTAssertThrowsError(try ActionEnvelope.propose(
            capability: .budgetAdjust, intent: "x", evidence: [],
            impact: ActionImpact(affectedCount: 0, amountMinorDelta: 0, summary: ""),
            previewText: "x", autonomyLevel: "confirm", payloadJSON: "{}",
            idempotencyKey: "k1", at: now
        ), "没有证据的信封不能建（INV-16）")

        XCTAssertThrowsError(try ActionEnvelope.propose(
            capability: .budgetAdjust, intent: "x",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "l")],
            impact: ActionImpact(affectedCount: 0, amountMinorDelta: 0, summary: ""),
            previewText: "  ", autonomyLevel: "confirm", payloadJSON: "{}",
            idempotencyKey: "k2", at: now
        ), "没有预览文案的信封不能建（决策卡没东西可展示）")

        XCTAssertThrowsError(try ActionEnvelope.propose(
            capability: .budgetAdjust, intent: "x",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "l")],
            impact: ActionImpact(affectedCount: 0, amountMinorDelta: 0, summary: ""),
            previewText: "ok", autonomyLevel: "confirm", payloadJSON: "{}",
            idempotencyKey: "", at: now
        ), "幂等键不能空")
    }

    /// 本阶段能力一律**不动真钱**（类型级保证，不是约定）。
    func testNoCapabilityMovesMoneyInS1() {
        for capability in ActionCapability.allCases {
            XCTAssertFalse(capability.movesMoney, "S1 不允许任何动真钱能力：\(capability)")
        }
    }

    func testNewEnvelopeStartsProposed() throws {
        let envelope = try makeEnvelope()
        XCTAssertEqual(envelope.state, .proposed)
        XCTAssertFalse(envelope.canExecute, "proposed 不能直接执行（必须先授权）")
        XCTAssertEqual(envelope.capability, .budgetAdjust)
        XCTAssertEqual(envelope.evidence.count, 1)
    }

    // MARK: - 合法迁移

    func testHappyPathTransitionsRecordTimestamps() throws {
        var envelope = try makeEnvelope()
        envelope = try ActionEnvelopeMachine.transition(envelope, to: .authorized, at: now.addingTimeInterval(10))
        XCTAssertEqual(envelope.state, .authorized)
        XCTAssertNotNil(envelope.authorizedAt)
        XCTAssertTrue(envelope.canExecute)

        envelope = try ActionEnvelopeMachine.transition(envelope, to: .executing, at: now.addingTimeInterval(11))
        XCTAssertFalse(envelope.canExecute, "执行中不能再次执行（防重复）")

        envelope = try ActionEnvelopeMachine.transition(envelope, to: .verified, at: now.addingTimeInterval(12))
        XCTAssertEqual(envelope.state, .verified)
        XCTAssertNotNil(envelope.verifiedAt)

        envelope = try ActionEnvelopeMachine.transition(envelope, to: .revoked, at: now.addingTimeInterval(20))
        XCTAssertEqual(envelope.state, .revoked)
        XCTAssertNotNil(envelope.revokedAt)
    }

    /// 失败路径：executing → failed 必须带原因（Unknown ≠ Failed，但 Failed 必须有 why）。
    func testFailureRequiresReason() throws {
        var envelope = try makeEnvelope()
        envelope = try ActionEnvelopeMachine.transition(envelope, to: .authorized, at: now)
        envelope = try ActionEnvelopeMachine.transition(envelope, to: .executing, at: now)
        XCTAssertThrowsError(try ActionEnvelopeMachine.transition(envelope, to: .failed, at: now)) {
            guard case ActionEnvelopeError.failureReasonRequired = $0 else {
                return XCTFail("应要求失败原因，实际 \($0)")
            }
        }
        let failed = try ActionEnvelopeMachine.transition(
            envelope, to: .failed, at: now, failureReason: "读回校验不一致：预算未生效"
        )
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failureReason, "读回校验不一致：预算未生效")
    }

    // MARK: - 非法迁移（矩阵）

    func testIllegalTransitionsAreRejected() throws {
        let proposed = try makeEnvelope()
        // proposed 不能直接执行/验证/撤销
        for target in [EnvelopeState.executing, .verified, .revoked] {
            XCTAssertThrowsError(
                try ActionEnvelopeMachine.transition(proposed, to: target, at: now),
                "proposed → \(target) 应被拒绝"
            )
        }

        var authorized = try ActionEnvelopeMachine.transition(proposed, to: .authorized, at: now)
        XCTAssertThrowsError(try ActionEnvelopeMachine.transition(authorized, to: .verified, at: now),
                             "跳过执行不能直接验证（Execution ≠ Completion）")

        authorized = try ActionEnvelopeMachine.transition(authorized, to: .executing, at: now)
        let verified = try ActionEnvelopeMachine.transition(authorized, to: .verified, at: now)
        for target in [EnvelopeState.authorized, .executing, .proposed] {
            XCTAssertThrowsError(
                try ActionEnvelopeMachine.transition(verified, to: target, at: now),
                "verified → \(target) 是回退，必须拒绝"
            )
        }
    }

    /// 终态（revoked/failed/expired）不能再变——尤其不能"复活"。
    func testTerminalStatesAreFinal() throws {
        var envelope = try makeEnvelope()
        envelope = try ActionEnvelopeMachine.transition(envelope, to: .expired, at: now)
        for target in EnvelopeState.allCases where target != .expired {
            XCTAssertThrowsError(try ActionEnvelopeMachine.transition(envelope, to: target, at: now),
                                 "expired 不能迁到 \(target)")
        }
    }

    /// 授权有窗口：过期授权不可执行（INV：stale execution = 0）。
    func testExpiredAuthorizationCannotExecute() throws {
        var envelope = try makeEnvelope()
        envelope = try ActionEnvelopeMachine.transition(envelope, to: .authorized, at: now)
        let stale = try ActionEnvelopeMachine.transition(envelope, to: .expired, at: now.addingTimeInterval(86_400))
        XCTAssertFalse(stale.canExecute)
        XCTAssertThrowsError(try ActionEnvelopeMachine.transition(stale, to: .executing, at: now.addingTimeInterval(86_400)))
    }

    /// 能力 → 是否允许"无需确认执行"。本阶段只允许 confirm 及以上（不自动动钱/配置）。
    func testCapabilityAuthorizationGuard() {
        for capability in ActionCapability.allCases {
            XCTAssertFalse(capability.allowsAutoExecutionInS1,
                           "S1 全部要求用户确认：\(capability)")
        }
    }
}
