import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangData

/// S2 第 4 步：**授权分级接线**（L2 确认 / L3 自动）+ 首页呈现口径。
///
/// 自动执行的三条底线：
/// 1. 只有策略允许时才自动（默认全部要确认）；
/// 2. 自动执行同样走完整四段（authorize→execute→verify），**留审计、可撤销**；
/// 3. 动钱能力永远不自动（双保险，即使策略写错）。
final class AutonomyAndSurfaceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, CategoryRecord) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let category = try await store.createCategory(name: "测试自动", kind: .expense)
        return (store, category)
    }

    private func envelope(category: CategoryRecord, minor: Int64 = 150_000) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: .budgetAdjust,
            intent: "把测试分类预算调到 \(minor) 分",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "近 3 个月均超支")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: minor, summary: "预算调整"),
            previewText: "把预算调到 \(minor) 分",
            autonomyLevel: "auto",
            payloadJSON: """
            {"categoryID":"\(category.id.rawValue.uuidString)","monthlyMinor":\(minor)}
            """,
            idempotencyKey: "auto-budget-\(minor)",
            at: now
        )
    }

    private struct AllowAllPolicy: ActionAutonomyPolicy {
        func allowsAutomaticExecution(capability: ActionCapability, impact: ActionImpact) -> Bool { true }
    }

    private func runner(_ store: LedgerStore, policy: any ActionAutonomyPolicy) -> ActionEnvelopeRunner {
        ActionEnvelopeRunner(
            store: store,
            registry: ActionExecutorRegistry(executors: [
                BudgetAdjustExecutor(budgets: store, categories: store),
            ]),
            autonomy: policy
        )
    }

    // MARK: - 授权分级

    func testDefaultPolicyNeverAutoExecutes() async throws {
        let (store, category) = try await makeStore()
        let runner = runner(store, policy: ConfirmAllActionsPolicy())
        let proposed = try await runner.propose(try envelope(category: category))
        let step = try await runner.autoExecuteIfAllowed(id: proposed.envelope.id, at: now)
        XCTAssertNil(step, "默认策略必须等人确认")
        let after = try await store.fetchActionEnvelope(id: proposed.envelope.id)
        XCTAssertEqual(after?.state, .proposed)
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertNil(budgets.first { $0.categoryID == category.id })
    }

    func testAllowedPolicyAutoExecutesWithAuditAndUndo() async throws {
        let (store, category) = try await makeStore()
        let runner = runner(store, policy: AllowAllPolicy())
        let proposed = try await runner.propose(try envelope(category: category))
        let step = try await runner.autoExecuteIfAllowed(id: proposed.envelope.id, at: now)
        let envelopeAfter = try XCTUnwrap(step?.envelope)
        XCTAssertEqual(envelopeAfter.state, .verified, envelopeAfter.failureReason ?? "")

        // 审计必须能看出"是策略自动执行的"，而不是用户点的
        let audit = try await store.fetchActionAudit(envelopeID: proposed.envelope.id)
        XCTAssertEqual(audit.map(\.event), ["proposed", "authorized", "executing", "verified"])
        XCTAssertEqual(audit.first { $0.event == "authorized" }?.actor, "policy:auto")

        // 自动执行也必须可撤销（INV-22 不因"自动"而豁免）
        _ = try await runner.undo(id: proposed.envelope.id, at: now)
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertNil(budgets.first { $0.categoryID == category.id })
        let afterUndo = try await store.fetchActionEnvelope(id: proposed.envelope.id)
        XCTAssertEqual(afterUndo?.state, .revoked)
    }

    /// 自动执行失败 → failed（不许因为"没人看着"就静默吞掉）。
    func testAutoExecutionFailureLandsFailed() async throws {
        struct BadExecutor: ActionExecuting {
            let capability: ActionCapability = .budgetAdjust
            func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                throw ActionExecutionError.preconditionFailed("目标不存在")
            }
            func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .failed(reason: "n/a")
            }
            func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .failed(reason: "n/a")
            }
        }
        let (store, category) = try await makeStore()
        let runner = ActionEnvelopeRunner(
            store: store, registry: ActionExecutorRegistry(executors: [BadExecutor()]),
            autonomy: AllowAllPolicy()
        )
        let proposed = try await runner.propose(try envelope(category: category))
        let step = try await runner.autoExecuteIfAllowed(id: proposed.envelope.id, at: now)
        XCTAssertEqual(step?.envelope.state, .failed)
        let audit = try await store.fetchActionAudit(envelopeID: proposed.envelope.id)
        XCTAssertEqual(audit.last?.event, "failed")
    }

    // MARK: - 首页呈现口径（唯一入口）

    private func candidate(_ id: String, priority: PriorityLevel, requiresAction: Bool = false) -> IntelligenceCandidate {
        IntelligenceCandidate(
            id: id, source: "test", title: "t", detail: "d",
            priority: priority, materiality: 0.5, interventionValue: 0.5,
            requiresAction: requiresAction, evidenceCount: 1, episodeKey: id
        )
    }

    func testSurfaceKeepsActionCandidateAsOnlyPrimary() {
        let action = candidate("action:1", priority: .p1, requiresAction: true)
        let insight = candidate("insight:1", priority: .p2)
        let insight2 = candidate("insight:2", priority: .p3)
        let late = candidate("insight:3", priority: .p3)
        let tower = ControlTower.evaluate(
            trigger: .appLaunch, candidates: [action, insight, insight2, late],
            budget: AttentionBudget(dailyLimit: 5, highPriorityLimit: 2),
            notificationHistory: [], now: now
        )
        let surface = AttentionSurfacing.surface(
            tower, actionCandidateIDs: ["action:1"], maxSecondary: 2
        )
        XCTAssertEqual(surface.primaryActionCandidateID, "action:1")
        XCTAssertEqual(surface.secondaryPlans.count, 2, "次级最多 2 条")
        XCTAssertFalse(surface.secondaryPlans.contains { $0.candidate.id == "action:1" },
                       "动作候选不能同时出现在次级里（同一件事只呈现一次）")
    }

    func testSurfaceExcludesSilencedAndReportsSilentCount() {
        let action = candidate("action:1", priority: .p1, requiresAction: true)
        let noisy = candidate("noise:1", priority: .p3)
        let tower = ControlTower.evaluate(
            trigger: .appLaunch, candidates: [action, noisy],
            budget: AttentionBudget(dailyLimit: 0, highPriorityLimit: 0),
            notificationHistory: [], now: now
        )
        let surface = AttentionSurfacing.surface(tower, actionCandidateIDs: ["action:1"])
        XCTAssertEqual(surface.primaryActionCandidateID, "action:1", "P1 动作候选不被预算挤掉")
        XCTAssertTrue(surface.secondaryPlans.isEmpty, "被静默的不能出现在次级")
        XCTAssertEqual(surface.silencedCount, 1)
    }
}
