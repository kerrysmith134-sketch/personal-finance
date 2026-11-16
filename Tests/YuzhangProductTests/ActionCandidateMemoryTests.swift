import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct

/// S3：候选的记忆丰富与硬偏好否决。
final class ActionCandidateMemoryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func budgetCandidate() -> ActionCandidate {
        let suggestion = BudgetSuggestion(
            categoryID: CategoryID(), categoryName: "餐饮", suggestedMinor: 150_000,
            activeMonths: 3, windowMonths: 6, confidence: 0.8, explanation: "近 3 个月月均支出"
        )
        return ActionCandidateBuilder.budgetAdjust(
            suggestion: suggestion, currentBudgetMinor: nil
        )!
    }

    private func memory(
        kind: MemoryKind, key: String, value: String, confidence: Double = 0.8
    ) -> MemoryItem {
        MemoryItem(
            kind: kind, key: key, value: value, source: "test",
            confidence: confidence, evidenceCount: 5, scopeDays: 90,
            createdAt: now.addingTimeInterval(-86_400)
        )
    }

    func testEnrichAddsMemoryEvidenceAfterLedgerEvidence() {
        let context = ActionMemoryContext(
            memories: [memory(kind: .behavioralPattern, key: "pattern.spending.weekend",
                              value: "周末日均是工作日的 2 倍")],
            now: now
        )
        let base = budgetCandidate()
        guard case .enriched(let enriched) = ActionCandidateMemory.enrich(base, memories: context) else {
            return XCTFail("不该被否决")
        }
        XCTAssertEqual(enriched.evidence.last?.kind, .memory)
        XCTAssertEqual(enriched.evidence.last?.id, "pattern.spending.weekend")
        XCTAssertGreaterThan(enriched.evidence.count, base.evidence.count)
        XCTAssertEqual(enriched.idempotencyKey, base.idempotencyKey,
                       "丰富记忆不能改变幂等键（否则刷新会开出第二张卡）")
    }

    func testEnrichWithoutRelevantMemoryKeepsCandidate() {
        let context = ActionMemoryContext(memories: [], now: now)
        let base = budgetCandidate()
        guard case .enriched(let enriched) = ActionCandidateMemory.enrich(base, memories: context) else {
            return XCTFail("没有记忆时不该否决")
        }
        XCTAssertEqual(enriched.evidence.count, base.evidence.count)
    }

    func testUserPreferenceVetoesCandidateWithReason() {
        let context = ActionMemoryContext(
            memories: [memory(kind: .userStatement,
                              key: "preference.action.budgetAdjust.disabled",
                              value: "不要自己动我的预算")],
            now: now
        )
        guard case .vetoed(let reason) = ActionCandidateMemory.enrich(budgetCandidate(), memories: context) else {
            return XCTFail("用户明确说过不要 → 必须否决")
        }
        XCTAssertTrue(reason.contains("不要自己动我的预算"), reason)
        XCTAssertTrue(reason.contains("还是办吧"), "否决也要给出路，不能只是拒绝")
    }
}
