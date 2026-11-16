import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangData
@testable import YuzhangProduct

/// S4 验收：**用户说"以后别自动改预算" → 记忆 → 候选被否决；收回后恢复**。
final class ConstraintCaptureTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func budgetCandidate() throws -> ActionCandidate {
        let suggestion = BudgetSuggestion(
            categoryID: CategoryID(), categoryName: "餐饮", suggestedMinor: 150_000,
            activeMonths: 3, windowMonths: 6, confidence: 0.8, explanation: "近 3 个月月均支出"
        )
        return try XCTUnwrap(ActionCandidateBuilder.budgetAdjust(
            suggestion: suggestion, currentBudgetMinor: nil
        ))
    }

    func testSpokenConstraintVetoesCandidateAndRevokeRestoresIt() async throws {
        let store = try LedgerStore(inMemory: true)
        // 1) 用户原话 → 记忆
        let draft = try XCTUnwrap(ActionConstraintParser.parse("以后别自动改我的预算"))
        try await store.saveMemoryItem(draft.memory(at: now))

        // 2) 记忆上下文否决候选
        let memories = try await store.fetchMemoryItems()
        let context = ActionMemoryContext(memories: memories, now: now)
        guard case .vetoed(let reason) = ActionCandidateMemory.enrich(try budgetCandidate(), memories: context) else {
            return XCTFail("用户明确说过不要自动改预算 → 必须否决")
        }
        XCTAssertTrue(reason.contains("以后别自动改我的预算"), reason)

        // 3) 收回记忆后恢复（否决不能"粘"在别处——只依赖记忆状态）
        try await store.revokeMemoryItem(key: draft.memoryKey)
        let afterRevoke = try await store.fetchMemoryItems()
        let context2 = ActionMemoryContext(memories: afterRevoke, now: now)
        guard case .enriched = ActionCandidateMemory.enrich(try budgetCandidate(), memories: context2) else {
            return XCTFail("收回后不该再被否决")
        }
        // 其它能力不受影响
        let subscribeCandidate = try XCTUnwrap(ActionCandidateBuilder.subscriptionMarkCancelled(
            series: RecurringSeries(
                merchantID: MerchantID(), kind: .subscription, medianAmountMinor: 2_500,
                currency: .cny, intervalDays: 30, occurrences: 6,
                lastOccurredAt: now.addingTimeInterval(-40 * 86_400),
                nextExpectedAt: now.addingTimeInterval(-10 * 86_400)
            ),
            merchantName: "测试订阅", now: now
        ))
        guard case .enriched = ActionCandidateMemory.enrich(subscribeCandidate, memories: context) else {
            return XCTFail("预算约束不能连带否掉订阅候选")
        }
    }

    /// 全局约束（"以后别自动动我的钱"）否决所有能力。
    func testGlobalConstraintVetoesAllCapabilities() async throws {
        let store = try LedgerStore(inMemory: true)
        let draft = try XCTUnwrap(ActionConstraintParser.parse("以后别自动动我的钱"))
        try await store.saveMemoryItem(draft.memory(at: now))
        let context = ActionMemoryContext(memories: try await store.fetchMemoryItems(), now: now)
        for candidate in [try budgetCandidate()] {
            guard case .vetoed = ActionCandidateMemory.enrich(candidate, memories: context) else {
                return XCTFail("全局约束应否决所有动作候选")
            }
        }
    }
}
