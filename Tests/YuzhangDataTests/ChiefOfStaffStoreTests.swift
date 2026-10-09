import XCTest
@testable import YuzhangData

/// Chief-of-Staff 持久化（迁移 005）：Episode 可重放、判决可审计、干预结果可回流并度量精确度。
final class ChiefOfStaffStoreTests: XCTestCase {
    private var store: LedgerStore!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
    }

    func testEpisodeUpsertAndFetch() async throws {
        let episode = EpisodeRecord(
            id: "ep-1", key: "goal-drift", title: "「旅行基金」计划偏离",
            state: "detected", priority: "P1", updates: 0, openedAt: ref, lastTransitionAt: ref
        )
        try await store.upsertEpisode(episode)
        let initial = try await store.fetchEpisodes()
        XCTAssertEqual(initial.first?.state, "detected")

        // 状态推进后 upsert 覆盖（同一 Episode 不产生重复行）
        let advanced = EpisodeRecord(
            id: "ep-1", key: "goal-drift", title: "「旅行基金」计划偏离",
            state: "surfaced", priority: "P1", updates: 3, openedAt: ref,
            lastTransitionAt: ref.addingTimeInterval(600)
        )
        try await store.upsertEpisode(advanced)
        let all = try await store.fetchEpisodes()
        XCTAssertEqual(all.count, 1, "同一 Episode 只一行")
        XCTAssertEqual(all.first?.state, "surfaced")
        XCTAssertEqual(all.first?.updates, 3)
    }

    func testPriorityDecisionAuditTrail() async throws {
        try await store.recordPriorityDecision(
            candidateID: "c-1", episodeKey: "liquidity-break", rank: 1, score: 0.85,
            competingCount: 4, reason: "P0 且需行动、证据充分", policyVersion: "control-tower-v1", at: ref
        )
        let rows = try await store.fetchPriorityDecisions()
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.candidateID, "c-1")
        XCTAssertEqual(rows.first?.rank, 1)
        XCTAssertEqual(rows.first?.competing, 4)
        XCTAssertEqual(rows.first?.reason, "P0 且需行动、证据充分")
    }

    func testInterventionOutcomeReporting() async throws {
        let id = try await store.recordIntervention(
            episodeKey: "sub-renewal", title: "订阅即将扣费", channel: "insight",
            priority: "P2", reason: "P2 默认通道", at: ref
        )
        var records = try await store.fetchInterventions()
        XCTAssertEqual(records.count, 1)
        XCTAssertNil(records.first?.outcome, "初始无结果")

        try await store.recordInterventionOutcome(id: id, outcome: "acted", at: ref.addingTimeInterval(60))
        records = try await store.fetchInterventions()
        XCTAssertEqual(records.first?.outcome, "acted")
    }

    /// Intervention Precision：被采纳/明确有用的 ÷ 已回流结果的。
    func testInterventionPrecision() async throws {
        let acted = try await store.recordIntervention(episodeKey: "a", title: "A", channel: "suggestion",
                                                       priority: "P1", reason: "r", at: ref)
        let dismissed = try await store.recordIntervention(episodeKey: "b", title: "B", channel: "insight",
                                                           priority: "P2", reason: "r", at: ref)
        let helpful = try await store.recordIntervention(episodeKey: "c", title: "C", channel: "homeBrief",
                                                         priority: "P3", reason: "r", at: ref)
        let pending = try await store.recordIntervention(episodeKey: "d", title: "D", channel: "homeBrief",
                                                         priority: "P3", reason: "r", at: ref)
        _ = pending

        try await store.recordInterventionOutcome(id: acted, outcome: "acted", at: ref)
        try await store.recordInterventionOutcome(id: dismissed, outcome: "dismissed", at: ref)
        try await store.recordInterventionOutcome(id: helpful, outcome: "explicitlyHelpful", at: ref)

        // 3 条已回流，其中 2 条是好的 → 2/3；未回流的 pending 不计入分母
        let precision = try await store.interventionPrecision()
        XCTAssertEqual(precision, 2.0 / 3.0, accuracy: 0.0001)
    }

    func testPrecisionWithNoResolvedOutcomesIsOne() async throws {
        _ = try await store.recordIntervention(episodeKey: "x", title: "X", channel: "silent",
                                              priority: "P4", reason: "r", at: ref)
        let precision = try await store.interventionPrecision()
        XCTAssertEqual(precision, 1.0, "无回流结果时不误判为差")
    }
}
