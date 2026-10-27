import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// P1-3：AI 学习 Outbox——学习失败可重试，信号不丢。
///
/// 为什么值得单独一条链路：学习数据的价值在长期积累，**单条静默丢失不会报错**，
/// 只会让"哪种输入方式容易出错"的结论慢慢变偏，而没有任何报警会触发。
final class LearningOutboxTests: XCTestCase {
    private var store: LedgerStore!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
    }

    private func event(id: UUID = UUID(), field: String = "category") -> LearningEvent {
        LearningEvent(
            id: id,
            occurredAt: ref,
            subject: .transaction(UUID()),
            changes: [FieldChange(field: field, before: "餐饮", after: "交通", origin: .user)],
            provenance: .observation,
            modality: .voice
        )
    }

    /// 正常写入 → 不产生 outbox 积压。
    func testSuccessfulLearningWriteLeavesNoBacklog() async throws {
        try await store.recordLearningEvent(event())
        let backlog = try await store.pendingLearningOutboxCount()
        XCTAssertEqual(backlog, 0)
        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        XCTAssertEqual(events.count, 1)
    }

    /// 进 outbox 的事件 → drain 后真的写进学习表、积压清零。
    func testEnqueuedEventIsAppliedByDrain() async throws {
        let pending = event()
        try await store.enqueueLearningOutbox(pending, error: NSError(domain: "test", code: 1))
        let backlogBefore = try await store.pendingLearningOutboxCount()
        XCTAssertEqual(backlogBefore, 1)

        let applied = try await store.drainLearningOutbox()
        XCTAssertEqual(applied, 1)

        let backlogAfter = try await store.pendingLearningOutboxCount()
        XCTAssertEqual(backlogAfter, 0, "写成功后必须从 outbox 移除")
        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        XCTAssertTrue(events.contains { $0.id == pending.id }, "重试后事件必须真的落库")
    }

    /// 坏 payload → 不能静默丢弃：保留行、累计 attempts、记录 last_error。
    func testCorruptPayloadIsRetainedWithAttemptsAndError() async throws {
        try await store.executeForTesting(
            "INSERT INTO learning_outbox (id, payload, created_at, attempts, last_error) VALUES (?,?,?,?,?)",
            [.text(UUID().uuidString), .text("{not json"), .text(ISO8601.string(from: ref)), .int(0), .null]
        )
        let applied = try await store.drainLearningOutbox()
        XCTAssertEqual(applied, 0)

        let backlog = try await store.pendingLearningOutboxCount()
        XCTAssertEqual(backlog, 1, "解不开的事件不能被丢掉，否则等于静默丢失")

        let rows = try await store.rowsForTesting(
            "SELECT attempts, last_error FROM learning_outbox"
        )
        XCTAssertEqual(rows.first?["attempts"]?.int, 1)
        XCTAssertNotNil(rows.first?["last_error"]?.text)
    }

    /// 同一事件重复进 outbox → 只留一行（INSERT OR REPLACE），drain 只应用一次。
    func testSameEventEnqueuedTwiceIsSingleRow() async throws {
        let pending = event()
        try await store.enqueueLearningOutbox(pending)
        try await store.enqueueLearningOutbox(pending)
        let backlog = try await store.pendingLearningOutboxCount()
        XCTAssertEqual(backlog, 1)

        _ = try await store.drainLearningOutbox()
        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        XCTAssertEqual(events.filter { $0.id == pending.id }.count, 1)
    }
}
