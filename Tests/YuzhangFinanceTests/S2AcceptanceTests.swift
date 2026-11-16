import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangData
import YuzhangProduct

/// **S2 验收用例**（PRD v3：注意力唯一入口 / 授权分级 / 订阅验证闭环）。
///
/// 这三条是 S2 的验收口径；它们都必须是**自动化**可跑的，不依赖 UI 或真机。
final class S2AcceptanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    // MARK: - A1：注意力唯一入口（动作候选与洞察同台仲裁，不重复呈现）

    func testA1SingleAttentionEntry() throws {
        let action = IntelligenceCandidate.fromActionEnvelope(
            try ActionEnvelope.propose(
                capability: .budgetAdjust, intent: "调预算",
                evidence: [EvidenceRef(kind: .fact, id: "f", label: "近 3 个月超支")],
                impact: ActionImpact(affectedCount: 1, amountMinorDelta: 30_000, summary: "预算 +300"),
                previewText: "把餐饮预算调到 ¥1,500", autonomyLevel: "confirm",
                payloadJSON: "{}", idempotencyKey: "s2-a1", at: now
            ),
            now: now
        )
        let insights = (1...3).map { index in
            IntelligenceCandidate(
                id: "insight:\(index)", source: "nudge", title: "洞察 \(index)", detail: "",
                priority: .p3, materiality: 0.5, interventionValue: 0.5,
                requiresAction: false, evidenceCount: 1, episodeKey: "insight:\(index)"
            )
        }
        let tower = ControlTower.evaluate(
            trigger: .appLaunch, candidates: [action] + insights,
            budget: AttentionBudget(dailyLimit: 5, highPriorityLimit: 2),
            notificationHistory: [], now: now, calendar: calendar
        )
        let surface = AttentionSurfacing.surface(
            tower, actionCandidateIDs: [action.id], maxSecondary: 2
        )
        XCTAssertEqual(surface.primaryActionCandidateID, action.id,
                       "动作候选是唯一的主决策项")
        XCTAssertLessThanOrEqual(surface.secondaryPlans.count, 2, "次级 ≤2（注意力预算）")
        XCTAssertFalse(surface.secondaryPlans.contains { $0.candidate.id == action.id },
                       "同一件事不能既当决策卡又当次级洞察")
    }

    // MARK: - A2：授权分级（L3 自动也必须留审计、可撤销；默认仍要确认）

    private func makeStore() async throws -> (LedgerStore, CategoryRecord) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let category = try await store.createCategory(name: "测试S2", kind: .expense)
        return (store, category)
    }

    private func budgetEnvelope(_ category: CategoryRecord, key: String = "s2-a2") throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: .budgetAdjust,
            intent: "把测试预算调到 ¥1,500",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "近 3 个月均超支")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 30_000, summary: "预算 +300"),
            previewText: "把预算调到 ¥1,500", autonomyLevel: "auto",
            payloadJSON: """
            {"categoryID":"\(category.id.rawValue.uuidString)","monthlyMinor":150000}
            """,
            idempotencyKey: key, at: now
        )
    }

    private struct AllowAll: ActionAutonomyPolicy {
        func allowsAutomaticExecution(capability: ActionCapability, impact: ActionImpact) -> Bool { true }
    }

    func testA2AutonomyIsAuditableAndReversible() async throws {
        let (store, category) = try await makeStore()
        let runner = ActionEnvelopeRunner(
            store: store,
            registry: ActionExecutorRegistry(executors: [
                BudgetAdjustExecutor(budgets: store, categories: store),
            ]),
            autonomy: AllowAll()
        )
        let proposed = try await runner.propose(try budgetEnvelope(category))
        let step = try await runner.autoExecuteIfAllowed(id: proposed.envelope.id, at: now)
        XCTAssertEqual(step?.envelope.state, .verified, "授权范围内的动作可以自动完成")

        let audit = try await store.fetchActionAudit(envelopeID: proposed.envelope.id)
        XCTAssertEqual(audit.first { $0.event == "authorized" }?.actor, "policy:auto",
                       "自动执行必须能审计出'是策略执行的'")
        _ = try await runner.undo(id: proposed.envelope.id, at: now)
        let after = try await store.fetchActionEnvelope(id: proposed.envelope.id)
        XCTAssertEqual(after?.state, .revoked, "自动执行的也必须可撤销")

        // 默认策略：同样的动作必须等人确认
        let runner2 = ActionEnvelopeRunner(
            store: store,
            registry: ActionExecutorRegistry(executors: [
                BudgetAdjustExecutor(budgets: store, categories: store),
            ])
        )
        // 换幂等键：第一封已 revoked，重发同一键会（正确地）回到那封已撤销的信封
        let second = try await runner2.propose(try budgetEnvelope(category, key: "s2-a2-default-policy"))
        let noAuto = try await runner2.autoExecuteIfAllowed(id: second.envelope.id, at: now)
        XCTAssertNil(noAuto, "默认策略永远要求确认")
    }

    // MARK: - A3：订阅取消 → 扣款消失验证闭环

    func testA3SubscriptionCancellationLoop() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let merchant = MerchantID()
        let series = RecurringSeries(
            merchantID: merchant, kind: .subscription, medianAmountMinor: 2_500,
            currency: .cny, intervalDays: 30, occurrences: 6,
            lastOccurredAt: now.addingTimeInterval(-40 * 86_400),
            nextExpectedAt: now.addingTimeInterval(-10 * 86_400)
        )
        let candidate = try XCTUnwrap(ActionCandidateBuilder.subscriptionMarkCancelled(
            series: series, merchantName: "测试订阅", now: now
        ))
        let runner = ActionEnvelopeRunner(
            store: store,
            registry: ActionExecutorRegistry(executors: [
                SubscriptionMarkCancelledExecutor(cancellations: store),
            ])
        )
        let proposed = try await runner.propose(try candidate.envelope(at: now))
        _ = try await runner.authorize(id: proposed.envelope.id, at: now)
        let step = try await runner.executeAuthorized(id: proposed.envelope.id, at: now)
        XCTAssertEqual(step.envelope.state, .verified, step.envelope.failureReason ?? "")

        let saved = try await store.fetchSubscriptionCancellations()
        XCTAssertEqual(saved.count, 1)
        // 账本无扣款 + 已过预期扣款日 → 引擎判定已验证，并算出年化省下
        let outcome = SubscriptionCancellationEngine.evaluate(saved[0], transactions: [], now: now)
        XCTAssertEqual(outcome.state, .verified)
        XCTAssertEqual(outcome.annualSavingMinor, 30_417)

        // 出现同额扣款 → 取消没生效（要提醒用户），且不再计入节省
        let charge = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 2_500, currency: .cny),
            occurredAt: now.addingTimeInterval(-5 * 86_400), merchantID: merchant, source: .manual
        )
        let chargedOutcome = SubscriptionCancellationEngine.evaluate(
            saved[0], transactions: [charge], now: now
        )
        XCTAssertEqual(chargedOutcome.state, .chargedAgain)
        XCTAssertEqual(SubscriptionCancellationEngine.verifiedAnnualSavings(
            saved, transactions: [charge], now: now
        ), 0)
    }
}
