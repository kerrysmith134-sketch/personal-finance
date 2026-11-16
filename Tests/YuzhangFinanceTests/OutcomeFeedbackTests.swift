import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangData

/// S3：动作结果回流（撤销/失败/不做 → 降权、降级、周结算）。
final class OutcomeFeedbackTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    private func envelope(
        capability: ActionCapability = .budgetAdjust, key: String
    ) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: capability, intent: "测试动作 \(key)",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "证据")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 10_000, summary: "影响"),
            previewText: "动作 \(key)", autonomyLevel: "confirm",
            payloadJSON: "{}", idempotencyKey: key, at: now
        )
    }

    /// 造一个在目标状态的已完成信封（走真实状态机，不伪造值）。
    private func settled(
        _ capability: ActionCapability, _ final: EnvelopeState, key: String
    ) throws -> ActionEnvelope {
        var e = try envelope(capability: capability, key: key)
        e = try ActionEnvelopeMachine.transition(e, to: .authorized, at: now)
        e = try ActionEnvelopeMachine.transition(e, to: .executing, at: now)
        switch final {
        case .verified: e = try ActionEnvelopeMachine.transition(e, to: .verified, at: now)
        case .failed: e = try ActionEnvelopeMachine.transition(e, to: .failed, at: now, failureReason: "读回不一致")
        case .revoked:
            e = try ActionEnvelopeMachine.transition(e, to: .verified, at: now)
            e = try ActionEnvelopeMachine.transition(e, to: .revoked, at: now)
        case .expired:
            var fresh = try envelope(capability: capability, key: key)
            e = try ActionEnvelopeMachine.transition(fresh, to: .expired, at: now)
        default: break
        }
        return e
    }

    // MARK: - 统计

    func testStatsCountStatesAndRates() throws {
        let envelopes = [
            try settled(.budgetAdjust, .verified, key: "v1"),
            try settled(.budgetAdjust, .verified, key: "v2"),
            try settled(.budgetAdjust, .revoked, key: "r1"),
            try settled(.budgetAdjust, .failed, key: "f1"),
            try envelope(capability: .budgetAdjust, key: "p1"),   // 未结束，不进分母
        ]
        let stats = ActionOutcomeStats.compute(from: envelopes)
        let budget = try XCTUnwrap(stats.stats(for: .budgetAdjust))
        XCTAssertEqual(budget.total, 5)
        XCTAssertEqual(budget.settled, 4, "proposed 不计入比率分母")
        XCTAssertEqual(budget.verified, 2)
        XCTAssertEqual(budget.revoked, 1)
        XCTAssertEqual(budget.failed, 1)
        XCTAssertEqual(budget.revokeRate ?? -1, 0.25, accuracy: 0.0001)
        XCTAssertEqual(budget.successRate ?? -1, 0.5, accuracy: 0.0001)
    }

    /// 样本不足 3 个不给比率（不冤枉新能力）。
    func testStatsWithholdRatesWhenSampleTooSmall() throws {
        let stats = ActionOutcomeStats.compute(from: [try settled(.goalCreate, .verified, key: "g1")])
        XCTAssertNil(stats.stats(for: .goalCreate)?.successRate)
        XCTAssertEqual(stats.reliabilityWeight(for: .goalCreate), 1.0, "没有样本时权重为 1")
        XCTAssertEqual(stats.autonomyAdvice(for: .goalCreate), .keep)
    }

    func testReliabilityWeightDropsWithBadOutcomes() throws {
        let bad = [
            try settled(.categorizeBatch, .revoked, key: "b1"),
            try settled(.categorizeBatch, .revoked, key: "b2"),
            try settled(.categorizeBatch, .expired, key: "b3"),
            try settled(.categorizeBatch, .failed, key: "b4"),
        ]
        let stats = ActionOutcomeStats.compute(from: bad)
        let weight = stats.reliabilityWeight(for: .categorizeBatch)
        XCTAssertLessThan(weight, 0.8, "撤销/失败/不做多 → 明显降权")
        XCTAssertGreaterThanOrEqual(weight, 0.4, "降权有下限（不至于完全不提）")
    }

    // MARK: - 授权建议与候选降级

    func testHighRevokeRateSuggestsConfirmation() throws {
        let envelopes =
            try (1...3).map { try settled(.budgetAdjust, .revoked, key: "rv\($0)") }
            + [try settled(.budgetAdjust, .verified, key: "ok1")]
        let advice = ActionOutcomeStats.compute(from: envelopes).autonomyAdvice(for: .budgetAdjust)
        guard case .requireConfirmation(let reason) = advice else {
            return XCTFail("撤销率 75% 应退回确认，实际 \(advice)")
        }
        XCTAssertTrue(reason.contains("撤销"), reason)
    }

    func testVeryHighFailureRateSuspendsAutonomy() throws {
        let envelopes =
            try (1...3).map { try settled(.categorizeBatch, .failed, key: "fl\($0)") }
            + [try settled(.categorizeBatch, .verified, key: "ok2")]
        let advice = ActionOutcomeStats.compute(from: envelopes).autonomyAdvice(for: .categorizeBatch)
        guard case .pauseCapability(let reason) = advice else {
            return XCTFail("失败率 75% 应暂停自动，实际 \(advice)")
        }
        XCTAssertTrue(reason.contains("失败"), reason)
    }

    func testCandidateFromEnvelopeIsDowngradedWhenUnreliable() throws {
        let envelopes =
            try (1...4).map { try settled(.budgetAdjust, .failed, key: "fl\($0)") }
        let stats = ActionOutcomeStats.compute(from: envelopes)
        let candidate = IntelligenceCandidate.fromActionEnvelope(
            try envelope(capability: .budgetAdjust, key: "new"), now: now, stats: stats
        )
        XCTAssertEqual(candidate.priority, .p2, "失败率高的能力不能再享受 P1 免注意力预算")
        XCTAssertLessThan(candidate.materiality, 0.85, "同时降权")
    }

    func testAutoExecutionIsBlockedWhenAdviceIsNotKeep() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let category = try await store.createCategory(name: "测试回流", kind: .expense)
        let envelopes =
            try (1...4).map { try settled(.budgetAdjust, .revoked, key: "rv\($0)") }
        let stats = ActionOutcomeStats.compute(from: envelopes)

        struct AllowAll: ActionAutonomyPolicy {
            func allowsAutomaticExecution(capability: ActionCapability, impact: ActionImpact) -> Bool { true }
        }
        let runner = ActionEnvelopeRunner(
            store: store,
            registry: ActionExecutorRegistry(executors: [
                BudgetAdjustExecutor(budgets: store, categories: store),
            ]),
            autonomy: AllowAll()
        )
        let proposed = try await runner.propose(try ActionEnvelope.propose(
            capability: .budgetAdjust, intent: "调预算",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "证据")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 30_000, summary: "影响"),
            previewText: "调预算", autonomyLevel: "auto",
            payloadJSON: """
            {"categoryID":"\(category.id.rawValue.uuidString)","monthlyMinor":150000}
            """,
            idempotencyKey: "stats-gate", at: now
        ))
        let step = try await runner.autoExecuteIfAllowed(
            id: proposed.envelope.id, at: now, stats: stats
        )
        XCTAssertNil(step, "撤销率过高时即使策略允许也不能自动执行（结果回流优先）")
        let after = try await store.fetchActionEnvelope(id: proposed.envelope.id)
        XCTAssertEqual(after?.state, .proposed)
    }

    // MARK: - 周结算

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    func testWeeklyReviewCountsHonestly() throws {
        let week = WeeklyOpsReview.currentWeekInterval(reference: date(2026, 11, 16), calendar: calendar)
        XCTAssertEqual(week.contains(date(2026, 11, 16)), true)
        XCTAssertEqual(week.contains(date(2026, 11, 22)), true, "周日是本周最后一天")
        XCTAssertEqual(week.contains(date(2026, 11, 23)), false, "下周一在本周之外（半开区间）")

        let base = date(2026, 11, 16)
        var verified = try envelope(capability: .budgetAdjust, key: "w-v")
        verified = try ActionEnvelopeMachine.transition(verified, to: .authorized, at: base)
        verified = try ActionEnvelopeMachine.transition(verified, to: .executing, at: base)
        verified = try ActionEnvelopeMachine.transition(verified, to: .verified, at: base)
        var failed = try envelope(capability: .categorizeBatch, key: "w-f")
        failed = try ActionEnvelopeMachine.transition(failed, to: .authorized, at: base)
        failed = try ActionEnvelopeMachine.transition(failed, to: .executing, at: base)
        failed = try ActionEnvelopeMachine.transition(failed, to: .failed, at: base, failureReason: "读回不一致")

        let merchant = MerchantID()
        let cancellation = SubscriptionCancellation(
            merchantID: merchant, merchantName: "测试订阅", amountMinor: 2_500,
            currency: .cny, intervalDays: 30,
            cancelledAt: base.addingTimeInterval(-40 * 86_400),
            expectedNextChargeAt: base.addingTimeInterval(-10 * 86_400),
            createdAt: base.addingTimeInterval(-40 * 86_400)
        )
        let review = WeeklyOpsReview.compose(
            period: week, envelopes: [verified, failed], cancellations: [cancellation],
            transactions: [], currency: .cny, now: base, calendar: calendar
        )
        XCTAssertEqual(review.executedCount, 1)
        XCTAssertEqual(review.failedCount, 1)
        XCTAssertEqual(review.verifiedCancellationSavingsAnnualMinor, 30_417)
        XCTAssertTrue(review.headline.contains("办了 1 件事"), review.headline)
        XCTAssertTrue(review.details.contains { $0.contains("没办成") }, "失败必须如实列出")
    }

    func testWeeklyReviewSaysNothingWhenNothingHappened() throws {
        let base = date(2026, 11, 16)
        let week = WeeklyOpsReview.currentWeekInterval(reference: base, calendar: calendar)
        let review = WeeklyOpsReview.compose(
            period: week, envelopes: [], cancellations: [], transactions: [],
            currency: .cny, now: base, calendar: calendar
        )
        XCTAssertEqual(review.headline, "这周没有需要我办的事。")
        XCTAssertTrue(review.details.isEmpty)
    }
}
