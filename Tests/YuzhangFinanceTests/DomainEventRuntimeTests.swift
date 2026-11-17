import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// S6：事件运行时的消费语义（幂等 / 失败重试 / 崩溃恢复）。
private actor SeenCollector {
    private(set) var values: [String] = []
    func append(_ value: String) { values.append(value) }
}

final class DomainEventRuntimeTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private actor FakeQueue: DomainEventQueueing {
        struct Record {
            let event: DomainEvent
            var status: DomainEventStatus
            var attempts: Int
            var lastError: String?
        }

        private var records: [String: Record] = [:]
        private(set) var processedIDs: [DomainEventID] = []
        private(set) var failedMessages: [String] = []

        func enqueueDomainEvent(_ event: DomainEvent) async throws -> Bool {
            if records[event.dedupeKey] != nil { return false }
            records[event.dedupeKey] = Record(
                event: event, status: .pending, attempts: 0, lastError: nil
            )
            return true
        }

        func fetchPendingDomainEvents(
            limit: Int, maxAttempts: Int
        ) async throws -> [QueuedDomainEvent] {
            records.values
                .filter { ($0.status == .pending || $0.status == .failed) && $0.attempts < maxAttempts }
                .sorted { $0.event.occurredAt < $1.event.occurredAt }
                .prefix(limit)
                .map {
                    QueuedDomainEvent(
                        event: $0.event, status: $0.status,
                        attempts: $0.attempts, lastError: $0.lastError
                    )
                }
        }

        func markDomainEventProcessed(id: DomainEventID, at now: Date) async throws {
            processedIDs.append(id)
            if let key = records.first(where: { $0.value.event.id == id })?.key {
                records[key]?.status = .processed
                records[key]?.attempts += 1
            }
        }

        func markDomainEventFailed(id: DomainEventID, error: String, at now: Date) async throws {
            failedMessages.append(error)
            if let key = records.first(where: { $0.value.event.id == id })?.key {
                records[key]?.status = .failed
                records[key]?.lastError = error
                records[key]?.attempts += 1
            }
        }

        func count() -> Int { records.count }
        func record(for key: String) -> Record? { records[key] }
    }

    private func event(
        _ kind: DomainEventKind = .ledgerChanged, key: String = "ledger:1"
    ) -> DomainEvent {
        DomainEvent(kind: kind, occurredAt: now, dedupeKey: key)
    }

    func testPublishIsIdempotentByDedupeKey() async throws {
        let queue = FakeQueue()
        let runtime = DomainEventRuntime(queue: queue)
        let first = try await runtime.publish(event(key: "ledger:1"))
        let second = try await runtime.publish(event(key: "ledger:1"))
        XCTAssertTrue(first)
        XCTAssertFalse(second, "同一去重键只入队一次")
        let count = await queue.count()
        XCTAssertEqual(count, 1)
    }

    func testDrainProcessesEventsAndMarksThem() async throws {
        let queue = FakeQueue()
        let runtime = DomainEventRuntime(queue: queue)
        _ = try await runtime.publish(event(key: "ledger:1"))
        _ = try await runtime.publish(event(key: "ledger:2"))

        let seen = SeenCollector()
        let report = await runtime.drain { event in
            await seen.append(event.dedupeKey)
        }
        XCTAssertEqual(report.processed, 2)
        XCTAssertEqual(report.failed, 0)
        let seenKeys = await seen.values
        XCTAssertEqual(seenKeys.sorted(), ["ledger:1", "ledger:2"])
        let processedCount = await queue.processedIDs.count
        XCTAssertEqual(processedCount, 2)
    }

    func testHandlerFailureIsRecordedAndRetriedUpToMaxAttempts() async throws {
        let queue = FakeQueue()
        let runtime = DomainEventRuntime(queue: queue, maxAttempts: 2)
        _ = try await runtime.publish(event(key: "bad"))

        // 第 1 次：失败 → failed（attempts=1，仍可重试）
        let first = await runtime.drain { _ in throw NSError(domain: "test", code: 1) }
        XCTAssertEqual(first.failed, 1)
        let firstAttempts = await queue.record(for: "bad")?.attempts
        let firstStatus = await queue.record(for: "bad")?.status
        XCTAssertEqual(firstAttempts, 1)
        XCTAssertEqual(firstStatus, .failed)

        // 第 2 次：再失败 → attempts=2，达到上限后不再被取
        let second = await runtime.drain { _ in throw NSError(domain: "test", code: 1) }
        XCTAssertEqual(second.failed, 1)
        let secondAttempts = await queue.record(for: "bad")?.attempts
        XCTAssertEqual(secondAttempts, 2)
        let third = await runtime.drain { _ in }
        XCTAssertTrue(third.isEmpty, "达到重试上限的事件不再消费")
    }

    func testDrainContinuesAfterOneFailure() async throws {
        let queue = FakeQueue()
        let runtime = DomainEventRuntime(queue: queue)
        _ = try await runtime.publish(event(key: "a"))
        _ = try await runtime.publish(event(key: "b"))
        let report = await runtime.drain { event in
            if event.dedupeKey == "a" { throw NSError(domain: "test", code: 1) }
        }
        XCTAssertEqual(report.processed, 1)
        XCTAssertEqual(report.failed, 1)
        let bStatus = await queue.record(for: "b")?.status
        XCTAssertEqual(bStatus, .processed)
    }

    /// 崩溃恢复语义：未处理的事件保持 pending，下一次 drain 仍能处理。
    func testPendingEventsSurviveUntilProcessed() async throws {
        let queue = FakeQueue()
        let runtime = DomainEventRuntime(queue: queue)
        _ = try await runtime.publish(event(key: "crash"))
        // 模拟"上次进程在消费前崩了"：什么也没做
        let report = await runtime.drain { _ in }
        XCTAssertEqual(report.processed, 1, "下次启动仍要能消费到积压事件")
    }
}
