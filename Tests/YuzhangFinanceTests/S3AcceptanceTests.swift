import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangData
import YuzhangProduct

/// **S3 验收用例**（PRD v3 P2：结果回流 / Memory 一等上下文 / 周结算）。
final class S3AcceptanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    private func envelope(
        _ capability: ActionCapability, state: EnvelopeState, key: String
    ) throws -> ActionEnvelope {
        var e = try ActionEnvelope.propose(
            capability: capability, intent: "动作 \(key)",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "事实")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 10_000, summary: "影响"),
            previewText: "动作 \(key)", autonomyLevel: "confirm",
            payloadJSON: "{}", idempotencyKey: key, at: now
        )
        if state == .proposed { return e }
        e = try ActionEnvelopeMachine.transition(e, to: .authorized, at: now)
        if state == .expired { return try ActionEnvelopeMachine.transition(e, to: .expired, at: now) }
        e = try ActionEnvelopeMachine.transition(e, to: .executing, at: now)
        switch state {
        case .verified: return try ActionEnvelopeMachine.transition(e, to: .verified, at: now)
        case .failed: return try ActionEnvelopeMachine.transition(e, to: .failed, at: now, failureReason: "读回不一致")
        case .revoked:
            let verified = try ActionEnvelopeMachine.transition(e, to: .verified, at: now)
            return try ActionEnvelopeMachine.transition(verified, to: .revoked, at: now)
        default: return e
        }
    }

    // MARK: - A1：结果回流改变排序/授权，但不碰账本事实（INV-15）

    func testA1OutcomeFeedbackChangesRankingWithoutTouchingLedger() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let created = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let account = created.id
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("s3-a1"), type: .expense,
            amount: Money(unchecked: 3_000, currency: .cny),
            accountID: account, occurredAt: now, source: .manual
        ))
        let before = try await store.fetchTransactions()

        let history =
            try (1...4).map { try envelope(.budgetAdjust, state: .revoked, key: "rv\($0)") }
            + [try envelope(.budgetAdjust, state: .verified, key: "ok")]
        let stats = ActionOutcomeStats.compute(from: history)
        let advice = stats.autonomyAdvice(for: .budgetAdjust)
        guard case .requireConfirmation = advice else {
            return XCTFail("撤销率高应退回确认，实际 \(advice)")
        }
        let candidate = IntelligenceCandidate.fromActionEnvelope(
            try envelope(.budgetAdjust, state: .proposed, key: "new"), now: now, stats: stats
        )
        XCTAssertLessThan(candidate.materiality, 0.85, "结果回流必须影响候选排序")

        let after = try await store.fetchTransactions()
        XCTAssertEqual(before.map(\.id), after.map(\.id), "结果回流不能改账本事实（INV-15）")
        XCTAssertEqual(before.map(\.amount.minorUnits), after.map(\.amount.minorUnits))
    }

    // MARK: - A2：Memory 一等上下文（证据可点开 + 硬偏好能否决 + 可解释）

    func testA2MemoryIsFirstClassContext() throws {
        let memory = MemoryItem(
            kind: .behavioralPattern, key: "pattern.spending.weekend",
            value: "周末日均是工作日的 2 倍", source: "learning",
            confidence: 0.8, evidenceCount: 5, scopeDays: 90,
            createdAt: now.addingTimeInterval(-86_400)
        )
        let context = ActionMemoryContext(memories: [memory], now: now)
        let suggestion = BudgetSuggestion(
            categoryID: CategoryID(), categoryName: "餐饮", suggestedMinor: 150_000,
            activeMonths: 3, windowMonths: 6, confidence: 0.8, explanation: "近 3 个月月均支出"
        )
        let candidate = try XCTUnwrap(ActionCandidateBuilder.budgetAdjust(
            suggestion: suggestion, currentBudgetMinor: nil
        ))
        guard case .enriched(let enriched) = ActionCandidateMemory.enrich(candidate, memories: context) else {
            return XCTFail("不该被否决")
        }
        XCTAssertEqual(enriched.evidence.last?.kind, .memory)
        XCTAssertEqual(enriched.evidence.last?.id, "pattern.spending.weekend", "证据 id = 记忆 key，可回查")

        // 用户说过的硬偏好能否决提议，并给出人话原因
        let vetoMemory = MemoryItem(
            kind: .userStatement, key: "preference.action.budgetAdjust.disabled",
            value: "不要自己动我的预算", source: "user",
            confidence: 0.9, evidenceCount: 1, scopeDays: 365,
            createdAt: now.addingTimeInterval(-86_400)
        )
        let vetoContext = ActionMemoryContext(memories: [memory, vetoMemory], now: now)
        guard case .vetoed(let reason) = ActionCandidateMemory.enrich(candidate, memories: vetoContext) else {
            return XCTFail("用户明确说过不要 → 必须否决")
        }
        XCTAssertTrue(reason.contains("不要自己动我的预算"), reason)
    }

    // MARK: - A3：周结算数字可复核（与账本/信封/引擎对得上）

    func testA3WeeklyReviewIsReconcilable() throws {
        let base = calendar.date(from: DateComponents(year: 2026, month: 11, day: 16, hour: 12))!
        let week = WeeklyOpsReview.currentWeekInterval(reference: base, calendar: calendar)

        var verified = try envelope(.budgetAdjust, state: .proposed, key: "w-v")
        verified = try ActionEnvelopeMachine.transition(verified, to: .authorized, at: base)
        verified = try ActionEnvelopeMachine.transition(verified, to: .executing, at: base)
        verified = try ActionEnvelopeMachine.transition(verified, to: .verified, at: base)
        var failed = try envelope(.categorizeBatch, state: .proposed, key: "w-f")
        failed = try ActionEnvelopeMachine.transition(failed, to: .authorized, at: base)
        failed = try ActionEnvelopeMachine.transition(failed, to: .executing, at: base)
        failed = try ActionEnvelopeMachine.transition(failed, to: .failed, at: base, failureReason: "读回不一致")

        // 上周的信封不应计入本周
        var old = try envelope(.goalCreate, state: .proposed, key: "old")
        old = try ActionEnvelopeMachine.transition(old, to: .expired, at: base.addingTimeInterval(-8 * 86_400))

        let merchant = MerchantID()
        let cancellation = SubscriptionCancellation(
            merchantID: merchant, merchantName: "测试订阅", amountMinor: 2_500,
            currency: .cny, intervalDays: 30,
            cancelledAt: base.addingTimeInterval(-40 * 86_400),
            expectedNextChargeAt: base.addingTimeInterval(-10 * 86_400),
            createdAt: base.addingTimeInterval(-40 * 86_400)
        )
        let review = WeeklyOpsReview.compose(
            period: week, envelopes: [verified, failed, old], cancellations: [cancellation],
            transactions: [], currency: .cny, now: base, calendar: calendar
        )
        XCTAssertEqual(review.executedCount, 1)
        XCTAssertEqual(review.failedCount, 1)
        XCTAssertEqual(review.dismissedCount, 0, "上周的'不做'不计入本周")
        XCTAssertEqual(review.verifiedCancellationSavingsAnnualMinor,
                       SubscriptionCancellationEngine.annualSaving(of: cancellation),
                       "周结算的节省必须与引擎口径一致（可复核）")
        XCTAssertTrue(review.details.contains { $0.contains("没办成") })
    }

    // MARK: - A4："为什么这次不问你了"可解释

    func testA4ExplanationsExplainWhyNotAsked() throws {
        let rejected = MemoryItem(
            kind: .behavioralPattern, key: "pattern.spending.weekend",
            value: "周末消费 2 倍", source: "learning",
            confidence: 0.8, evidenceCount: 5, scopeDays: 90,
            createdAt: now.addingTimeInterval(-86_400),
            isRevoked: true
        )
        let memoryLines = ActionMemoryContext(memories: [rejected], now: now).explanations()
        XCTAssertEqual(memoryLines.count, 1)
        XCTAssertTrue(memoryLines[0].contains("收回"), memoryLines[0])

        let stats = ActionOutcomeStats(byCapability: [
            .categorizeBatch: .init(
                capability: .categorizeBatch, total: 5, verified: 1, revoked: 0,
                dismissed: 1, failed: 3
            ),
        ])
        let capabilityLines = stats.explanations()
        XCTAssertEqual(capabilityLines.count, 1)
        XCTAssertTrue(capabilityLines[0].contains("失败"), capabilityLines[0])
    }
}
