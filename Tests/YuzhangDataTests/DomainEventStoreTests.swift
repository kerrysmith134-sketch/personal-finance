import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// S6：事件队列的持久化语义（迁移 032）。
final class DomainEventStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func event(_ key: String, at offset: TimeInterval = 0) -> DomainEvent {
        DomainEvent(
            kind: .ledgerChanged,
            occurredAt: now.addingTimeInterval(offset),
            dedupeKey: key
        )
    }

    func testEnqueueAndFetchPending() async throws {
        let store = try LedgerStore(inMemory: true)
        let inserted = try await store.enqueueDomainEvent(event("ledger:1"))
        XCTAssertTrue(inserted)
        let pending = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 3)
        XCTAssertEqual(pending.count, 1)
        XCTAssertEqual(pending[0].event.dedupeKey, "ledger:1")
        XCTAssertEqual(pending[0].status, .pending)
    }

    /// 幂等：同 dedupeKey 第二次入队返回 false，队列里只有一条。
    func testEnqueueIsIdempotent() async throws {
        let store = try LedgerStore(inMemory: true)
        _ = try await store.enqueueDomainEvent(event("goal:7"))
        let second = try await store.enqueueDomainEvent(event("goal:7"))
        XCTAssertFalse(second)
        let pending = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 3)
        XCTAssertEqual(pending.count, 1)
    }

    func testProcessedEventLeavesQueue() async throws {
        let store = try LedgerStore(inMemory: true)
        _ = try await store.enqueueDomainEvent(event("ledger:2"))
        let pending = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 3)
        let id = try XCTUnwrap(pending.first?.event.id)
        try await store.markDomainEventProcessed(id: id, at: now)
        let after = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 3)
        XCTAssertTrue(after.isEmpty, "已处理事件不能再被消费（幂等完成）")
    }

    func testFailedEventRecordsAttemptsAndStopsAtLimit() async throws {
        let store = try LedgerStore(inMemory: true)
        _ = try await store.enqueueDomainEvent(event("ledger:3"))
        let pending = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 2)
        let id = try XCTUnwrap(pending.first?.event.id)
        try await store.markDomainEventFailed(id: id, error: "读回不一致", at: now)

        let retryable = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 2)
        XCTAssertEqual(retryable.count, 1, "失败但未达上限 → 仍会被重试")
        XCTAssertEqual(retryable[0].attempts, 1)
        XCTAssertEqual(retryable[0].lastError, "读回不一致")

        try await store.markDomainEventFailed(id: id, error: "又失败", at: now)
        let exhausted = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 2)
        XCTAssertTrue(exhausted.isEmpty, "达到重试上限后不再消费（保留记录可查，不无限重试）")
    }

    func testPendingEventsAreOrderedByOccurrence() async throws {
        let store = try LedgerStore(inMemory: true)
        _ = try await store.enqueueDomainEvent(event("late", at: 100))
        _ = try await store.enqueueDomainEvent(event("early", at: 0))
        let pending = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 3)
        XCTAssertEqual(pending.map { $0.event.dedupeKey }, ["early", "late"])
    }
}
