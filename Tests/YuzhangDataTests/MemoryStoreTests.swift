import XCTest
@testable import YuzhangDomain
@testable import YuzhangData

/// 记忆持久化（迁移 004）：记忆带来源/置信度/证据数/作用域，可取代但保留历史，可撤销。
final class MemoryStoreTests: XCTestCase {
    private var store: LedgerStore!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
    }

    func testSaveAndFetchMemory() async throws {
        let item = MemoryItem(
            kind: .behavioralPattern, key: "pattern.spending.weekend",
            value: "周末日均消费是工作日的 3.0 倍", source: "learning",
            confidence: 0.82, evidenceCount: 8, scopeDays: 90, createdAt: ref
        )
        try await store.saveMemoryItem(item)

        let fetched = try await store.fetchMemoryItems()
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched.first?.key, "pattern.spending.weekend")
        XCTAssertEqual(fetched.first?.kind, .behavioralPattern)
        XCTAssertEqual(fetched.first?.confidence ?? 0, 0.82, accuracy: 0.0001, "置信度必须往返无损")
        XCTAssertEqual(fetched.first?.evidenceCount, 8)
        XCTAssertEqual(fetched.first?.scopeDays, 90)
        XCTAssertTrue(fetched.first?.isActive == true)
    }

    /// 同 key 再写入 → 旧条目被取代但保留（审计可回溯），只有一条 active。
    func testSupersedeKeepsHistory() async throws {
        let first = MemoryItem(kind: .behavioralPattern, key: "pattern.spending.weekend",
                              value: "2.0 倍", source: "learning", confidence: 0.6,
                              evidenceCount: 3, createdAt: ref)
        try await store.saveMemoryItem(first)
        let second = MemoryItem(kind: .behavioralPattern, key: "pattern.spending.weekend",
                                value: "3.1 倍", source: "learning", confidence: 0.85,
                                evidenceCount: 9, createdAt: ref.addingTimeInterval(86_400))
        try await store.saveMemoryItem(second)

        let all = try await store.fetchMemoryItems()
        XCTAssertEqual(all.count, 2, "历史版本保留")
        let active = all.filter(\.isActive)
        XCTAssertEqual(active.count, 1, "同一 key 只能有一条生效")
        XCTAssertEqual(active.first?.value, "3.1 倍", "最新版本生效")
        XCTAssertEqual(all.first(where: { !$0.isActive })?.supersededBy, second.id)
    }

    func testRevokeMemory() async throws {
        let item = MemoryItem(kind: .merchantMapping, key: "merchant.星巴克.category",
                             value: "咖啡饮品", source: "learning", confidence: 0.9, createdAt: ref)
        try await store.saveMemoryItem(item)
        try await store.revokeMemoryItem(key: "merchant.星巴克.category")

        let active = try await store.fetchMemoryItems().filter(\.isActive)
        XCTAssertTrue(active.isEmpty, "用户撤销后不得再生效（AI 学到的东西可收回）")
        let all = try await store.fetchMemoryItems()
        XCTAssertEqual(all.count, 1, "撤销只标注取代，不物理删除（审计）")
    }

    func testLearningLogRecordsAcceptAndReject() async throws {
        try await store.logLearningVerdict(
            key: "pattern.spending.coffee", value: "每周 5 次咖啡", accepted: true,
            gates: [("evidence", true, "证据充足（8 次）")], confidence: 0.8, at: ref
        )
        try await store.logLearningVerdict(
            key: "pattern.spending.impulse", value: "冲动消费", accepted: false,
            gates: [("evidence", false, "证据不足（1 次 < 3）"), ("consistency", false, "一致率 50%")],
            confidence: 0, at: ref.addingTimeInterval(60)
        )
        let log = try await store.fetchLearningLog()
        XCTAssertEqual(log.count, 2)
        let rejected = log.first { $0.key == "pattern.spending.impulse" }
        XCTAssertEqual(rejected?.accepted, false)
        XCTAssertEqual(rejected?.reasons.count, 2, "拒绝理由必须落库（可审计、可解释）")
    }

    func testPersonalModelSnapshotRoundTrip() async throws {
        try await store.savePersonalModelSnapshot(
            modelVersion: "personal-model-v1", ledgerVersion: 42,
            maturityStage: "可用的个人模型", summaryJSON: "{\"patterns\":3}", at: ref
        )
        let latest = try await store.latestPersonalModelSnapshot()
        XCTAssertEqual(latest?.modelVersion, "personal-model-v1")
        XCTAssertEqual(latest?.ledgerVersion, 42)
        XCTAssertEqual(latest?.maturity, "可用的个人模型")
    }

    func testNoSnapshotReturnsNil() async throws {
        let latest = try await store.latestPersonalModelSnapshot()
        XCTAssertNil(latest, "无快照时诚实返回 nil，不编造")
    }
}
