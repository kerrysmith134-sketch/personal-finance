import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// S3：Memory 作为代理一等上下文（引用 → 可点开；否决 → 不提议；可解释 → 说清为什么）。
final class ActionMemoryContextTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func memory(
        kind: MemoryKind = .behavioralPattern, key: String, value: String,
        confidence: Double = 0.8, scopeDays: Int = 90, createdAt: Date? = nil,
        revoked: Bool = false, supersededBy: MemoryID? = nil
    ) -> MemoryItem {
        MemoryItem(
            kind: kind, key: key, value: value, source: "test",
            confidence: confidence, evidenceCount: 5,
            scopeDays: scopeDays,
            createdAt: createdAt ?? now.addingTimeInterval(-86_400),
            supersededBy: supersededBy, isRevoked: revoked
        )
    }

    // MARK: - 生效过滤

    func testOnlyActiveMemoriesParticipate() {
        let context = ActionMemoryContext(
            memories: [
                memory(key: "pattern.spending.weekend", value: "周末日均是工作日的 2 倍"),
                memory(key: "pattern.spending.low", value: "低置信", confidence: 0.2),
                memory(key: "pattern.spending.old", value: "过期",
                       scopeDays: 90, createdAt: now.addingTimeInterval(-400 * 86_400)),
                memory(key: "pattern.spending.revoked", value: "收回", revoked: true),
                memory(key: "pattern.spending.superseded", value: "被取代",
                       supersededBy: MemoryID()),
            ],
            now: now
        )
        XCTAssertEqual(context.activeMemories.map { $0.key }, ["pattern.spending.weekend"])
        XCTAssertEqual(context.revokedMemories.map { $0.key }, ["pattern.spending.revoked"])
    }

    // MARK: - 证据（引用）

    func testBudgetCandidateCitesSpendingPattern() throws {
        let context = ActionMemoryContext(
            memories: [memory(key: "pattern.spending.weekend", value: "周末日均是工作日的 2 倍")],
            now: now
        )
        let evidence = context.evidence(for: .budgetAdjust, text: "把餐饮预算调到 1500")
        XCTAssertEqual(evidence.count, 1)
        XCTAssertEqual(evidence[0].kind, .memory, "证据类型必须是 memory（可点开回查）")
        XCTAssertEqual(evidence[0].id, "pattern.spending.weekend")
    }

    func testGoalCandidateCitesIncomeRegularityOnly() {
        let context = ActionMemoryContext(
            memories: [
                memory(key: "pattern.income.regular", value: "收入按 30 天周期到账"),
                memory(key: "pattern.spending.weekend", value: "周末消费 2 倍"),
            ],
            now: now
        )
        let evidence = context.evidence(for: .goalCreate, text: "建一个旅行基金目标")
        XCTAssertEqual(evidence.map { $0.id }, ["pattern.income.regular"])
    }

    /// 关键词重叠需 ≥2 个双字片段：单个泛词（如「消费」）不算相关。
    func testKeywordOverlapRequiresMoreThanOneBigram() {
        let context = ActionMemoryContext(
            memories: [memory(key: "pattern.merchant.top", value: "最大支出商户：瑞幸咖啡（5 笔）")],
            now: now
        )
        let strong = context.evidence(for: .subscriptionMarkCancelled, text: "「瑞幸咖啡」好像已经取消成功了")
        XCTAssertEqual(strong.count, 1, "商户名足够重叠 → 引用")
        let weak = context.evidence(for: .subscriptionMarkCancelled, text: "这笔消费要不要改分类")
        XCTAssertTrue(weak.isEmpty, "只靠「消费」一个泛词不能算相关")
    }

    // MARK: - 否决（用户说过的硬偏好）

    func testUserStatementCanVetoCapability() throws {
        let context = ActionMemoryContext(
            memories: [memory(
                kind: .userStatement, key: "preference.action.budgetAdjust.disabled",
                value: "不要自己动我的预算"
            )],
            now: now
        )
        let veto = try XCTUnwrap(context.veto(capability: .budgetAdjust, text: "把预算调到 1500"))
        XCTAssertEqual(veto.memoryKey, "preference.action.budgetAdjust.disabled")
        XCTAssertTrue(veto.explanation.contains("不要自己动我的预算"), veto.explanation)
        // 其他能力不受影响
        XCTAssertNil(context.veto(capability: .categorizeBatch, text: "改分类"))
    }

    func testWeakOrRevokedPreferenceCannotVeto() {
        let learned = ActionMemoryContext(
            memories: [memory(
                kind: .behavioralPattern, key: "preference.action.budgetAdjust.disabled",
                value: "不要动预算"
            )],
            now: now
        )
        XCTAssertNil(learned.veto(capability: .budgetAdjust, text: "调预算"),
                     "行为模式不能当硬偏好否决（INV-11：用户纠正≠模型真值）")

        let revoked = ActionMemoryContext(
            memories: [memory(
                kind: .userStatement, key: "preference.action.budgetAdjust.disabled",
                value: "不要动预算", revoked: true
            )],
            now: now
        )
        XCTAssertNil(revoked.veto(capability: .budgetAdjust, text: "调预算"), "收回的偏好不能再否决")
    }

    // MARK: - 可解释

    func testExplanationsMentionRevokedMemoryAndDowngradedCapability() throws {
        let context = ActionMemoryContext(
            memories: [memory(
                kind: .behavioralPattern, key: "pattern.spending.weekend",
                value: "周末消费 2 倍", revoked: true
            )],
            now: now
        )
        XCTAssertEqual(context.explanations().count, 1)
        XCTAssertTrue(context.explanations()[0].contains("收回"))

        let stats = ActionOutcomeStats(byCapability: [
            .budgetAdjust: .init(
                capability: .budgetAdjust, total: 5, verified: 1, revoked: 3,
                dismissed: 1, failed: 0
            ),
        ])
        let statsLines = stats.explanations()
        XCTAssertEqual(statsLines.count, 1)
        XCTAssertTrue(statsLines[0].contains("调整预算"), statsLines[0])
        XCTAssertTrue(statsLines[0].contains("撤销"), statsLines[0])
    }
}
