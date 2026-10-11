import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 21 轮 TDD：**学习防火墙与"我能收回 AI 学到的东西"**。
///
/// 产品红线两条：① 一次性行为不得固化成偏好（证据不足/不一致/金额太小都要拦）；
/// ② 用户收回之后**不能立刻又被学回来**——否则"可撤销"只是一句空话。
final class LearningRevocationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func candidate(
        key: String = "pref.dining.weekend",
        value: String = "周末吃得好",
        evidence: Int,
        observations: Int,
        materiality: Int64 = 500_000,
        userStated: Bool = false,
        conflicts: Bool = false
    ) -> LearningCandidate {
        LearningCandidate(
            key: key, value: value, kind: .explicitPreference,
            evidenceCount: evidence, observationCount: observations,
            isUserStated: userStated, materialityMinor: materiality,
            conflictsWithExplicit: conflicts
        )
    }

    // MARK: 五道闸门

    /// 一次性行为（1 次观察）必须被拦。
    func testSingleOccurrenceIsNotLearned() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 1, observations: 1))
        XCTAssertFalse(decision.accepted, "一次行为不能变成长期记忆")
        XCTAssertTrue(decision.results.contains { $0.gate == .evidence && !$0.passed })
    }

    /// 证据够但一致性差（偶发）也要拦。
    func testInconsistentObservationsAreNotLearned() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 3, observations: 10))  // 30%
        XCTAssertFalse(decision.accepted)
        XCTAssertTrue(decision.results.contains { $0.gate == .consistency && !$0.passed })
    }

    /// 金额太小不值得记（实质性门槛），但**用户亲口说的**免检。
    func testTooSmallIsRejectedUnlessUserSaidIt() {
        XCTAssertFalse(LearningFirewall.evaluate(candidate(evidence: 5, observations: 5, materiality: 1_000)).accepted)
        XCTAssertTrue(LearningFirewall.evaluate(candidate(evidence: 5, observations: 5, materiality: 1_000, userStated: true)).accepted,
                      "用户亲口说的偏好要记（免实质性门槛）")
    }

    /// 受保护领域永不可改写（账本/宪法/权限/策略）——即使用户陈述也不行。
    func testProtectedDomainsAreNeverLearned() {
        for key in ["ledger.balance", "constitution.buffer", "permission.autoExecute", "policy.autonomy"] {
            let decision = LearningFirewall.evaluate(candidate(key: key, evidence: 5, observations: 5, userStated: true))
            XCTAssertFalse(decision.accepted, "\(key) 属于受保护领域")
            XCTAssertTrue(decision.results.contains { $0.gate == .risk && !$0.passed })
        }
    }

    /// 与显式设定冲突 → 显式优先。
    func testExplicitSettingWinsOverLearning() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 9, observations: 9, conflicts: true))
        XCTAssertFalse(decision.accepted)
        XCTAssertTrue(decision.results.contains { $0.gate == .conflict && !$0.passed })
    }

    /// 被拒的记录要带**可读理由**（学习判决页要能解释为什么没学）。
    func testRejectionsExplainThemselves() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 1, observations: 1))
        XCTAssertTrue(decision.results.allSatisfy { !$0.reason.isEmpty })
        XCTAssertFalse(decision.accepted)
        let (item, rejection) = LearningFirewall.toMemory(candidate(evidence: 1, observations: 1), createdAt: now)
        XCTAssertNil(item)
        XCTAssertNotNil(rejection, "被拒也要留下判决（要有档可查）")
    }

    /// 通过的候选给出置信度，且不超过 0.95（不宣称确定）。
    func testAcceptedConfidenceIsBounded() {
        let decision = LearningFirewall.evaluate(candidate(evidence: 20, observations: 20))
        XCTAssertTrue(decision.accepted)
        XCTAssertLessThanOrEqual(decision.confidence, 0.95)
        XCTAssertGreaterThan(decision.confidence, 0.5)
    }

    // MARK: 撤销必须"粘住"

    /// **用户收回后不能立刻又被学回来**：同一条候选、同样的证据，
    /// 撤销之后再次评估不应重新通过（否则"可撤销"是空话）。
    func testRevokedMemoryIsNotRelearnedImmediately() {
        let learning = candidate(evidence: 5, observations: 5)

        // 第一次：学下来
        let first = LearningRuntime.evaluate(
            candidates: [learning], existingActiveKeys: [], reference: now, now: now
        )
        XCTAssertEqual(first.count, 1)
        XCTAssertNotNil(first.first?.memory, "证据充足应当学下来")

        // 用户收回 → 该 key 进 revokedKeys → 同一份候选再次评估必须被跳过
        let afterRevoke = LearningRuntime.evaluate(
            candidates: [learning], existingActiveKeys: [],
            revokedKeys: [learning.key], reference: now, now: now
        )
        XCTAssertTrue(afterRevoke.isEmpty,
                      "撤销之后不该立刻把同一条又学回来（否则用户收回了也白收）")

        // 没撤销的 key 仍然会正常学习（别把闸门做成"什么都不学"）
        let unaffected = LearningRuntime.evaluate(
            candidates: [learning], existingActiveKeys: [], revokedKeys: ["other.key"],
            reference: now, now: now
        )
        XCTAssertEqual(unaffected.count, 1)
    }
}
