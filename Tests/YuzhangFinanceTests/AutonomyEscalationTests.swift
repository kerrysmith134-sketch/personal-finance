import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C2/C6：授权升降级建议 + 学习结果自动应用的安全门槛。
final class AutonomyEscalationTests: XCTestCase {

    private func stats(
        _ capability: ActionCapability, verified: Int, revoked: Int, failed: Int
    ) -> ActionOutcomeStats {
        ActionOutcomeStats(byCapability: [
            capability: .init(
                capability: capability,
                total: verified + revoked + failed,
                verified: verified, revoked: revoked,
                dismissed: 0, failed: failed
            ),
        ])
    }

    func testSuggestsUpgradeAfterEnoughSuccesses() {
        let suggestions = AutonomyEscalationAdvisor.suggest(
            stats: stats(.categorizeBatch, verified: 10, revoked: 0, failed: 0),
            levels: [.categorization: .confirm]
        )
        XCTAssertEqual(suggestions.count, 1)
        XCTAssertTrue(suggestions[0].isUpgrade)
        XCTAssertEqual(suggestions[0].suggested, .auto, "confirm 的下一档是 auto（order: …prepare, confirm, auto…）")
        XCTAssertTrue(suggestions[0].reason.contains("10"), suggestions[0].reason)
    }

    func testSuggestsDowngradeWhenRevokedOften() {
        let suggestions = AutonomyEscalationAdvisor.suggest(
            stats: stats(.budgetAdjust, verified: 7, revoked: 3, failed: 0),
            levels: [.budgetChange: .auto]
        )
        XCTAssertEqual(suggestions.count, 1)
        XCTAssertFalse(suggestions[0].isUpgrade)
        XCTAssertEqual(suggestions[0].suggested, .confirm, "auto 的下一档可以降到 confirm")
    }

    func testNoSuggestionWhenSampleTooSmall() {
        let suggestions = AutonomyEscalationAdvisor.suggest(
            stats: stats(.categorizeBatch, verified: 4, revoked: 0, failed: 0),
            levels: [.categorization: .confirm]
        )
        XCTAssertTrue(suggestions.isEmpty, "样本 <10 不下结论")
    }

    func testUnmappedCapabilityProducesNoSuggestion() {
        let suggestions = AutonomyEscalationAdvisor.suggest(
            stats: stats(.subscriptionMarkCancelled, verified: 10, revoked: 0, failed: 0),
            levels: [.categorization: .confirm]
        )
        XCTAssertTrue(suggestions.isEmpty, "没有对应授权档位的动作不做建议")
    }

    // MARK: - C6 自动应用门槛

    private func insight(
        kind: Insight.Kind, observations: Int, occurrences: Int,
        counterexamples: Int, confidence: Double,
        wired: Bool = true, reversible: Bool = true
    ) -> Insight {
        Insight(
            id: "i1", statement: "测试", kind: kind,
            observations: observations, occurrences: occurrences,
            counterexamples: counterexamples, confidence: confidence,
            proposal: Insight.Proposal(
                action: .narrowLearnedMapping(keyword: "咖啡"),
                expectedEffect: .mappingRevertRate, target: 0.2,
                isReversible: reversible
            )
        )
    }

    func testAutoAdoptOnlyForSafeWellSampledInsights() {
        let policy = LearningAutoAdoptionPolicy()
        XCTAssertTrue(policy.mayAutoAdopt(insight(
            kind: .consistentHabit, observations: 20, occurrences: 20,
            counterexamples: 0, confidence: 0.95
        )))
        XCTAssertFalse(policy.mayAutoAdopt(insight(
            kind: .modalityWeakness, observations: 20, occurrences: 20,
            counterexamples: 0, confidence: 0.95
        )), "解析器类改动不自动应用")
        XCTAssertFalse(policy.mayAutoAdopt(insight(
            kind: .consistentHabit, observations: 5, occurrences: 5,
            counterexamples: 0, confidence: 0.95
        )), "样本不足不自动应用")
        XCTAssertFalse(policy.mayAutoAdopt(insight(
            kind: .consistentHabit, observations: 20, occurrences: 20,
            counterexamples: 0, confidence: 0.5
        )), "置信度不足不自动应用")
        XCTAssertFalse(policy.mayAutoAdopt(insight(
            kind: .consistentHabit, observations: 20, occurrences: 20,
            counterexamples: 9, confidence: 0.95
        )), "反例太多不自动应用")
        XCTAssertFalse(policy.mayAutoAdopt(insight(
            kind: .consistentHabit, observations: 20, occurrences: 20,
            counterexamples: 0, confidence: 0.95, reversible: false
        )), "不可撤销的提案永不自动应用")
    }
}
