import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// B2：事件按 kind 分发（不再是"所有事件都干同一件事"）。
final class DomainEventHandlerRegistryTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private actor Collector {
        private(set) var calls: [String] = []
        func append(_ value: String) { calls.append(value) }
    }

    func testHandlersReceiveOnlyTheirKinds() async throws {
        let collector = Collector()
        var registry = DomainEventHandlerRegistry()
        registry.register(for: [.ledgerChanged]) { event in
            await collector.append("ledger:\(event.dedupeKey)")
        }
        registry.register(for: [.goalChanged]) { event in
            await collector.append("goal:\(event.dedupeKey)")
        }
        try await registry.handle(DomainEvent(kind: .ledgerChanged, occurredAt: now, dedupeKey: "a"))
        let calls = await collector.calls
        XCTAssertEqual(calls, ["ledger:a"])

        try await registry.handle(DomainEvent(kind: .budgetChanged, occurredAt: now, dedupeKey: "b"))
        let after = await collector.calls
        XCTAssertEqual(after, ["ledger:a"], "没有注册的 kind 不应被误处理")
    }

    func testMultipleHandlersRunInOrder() async throws {
        let collector = Collector()
        var registry = DomainEventHandlerRegistry()
        registry.register(for: [.subscriptionDetected]) { _ in await collector.append("first") }
        registry.register(for: [.subscriptionDetected]) { _ in await collector.append("second") }
        try await registry.handle(DomainEvent(
            kind: .subscriptionDetected, occurredAt: now, dedupeKey: "s"
        ))
        let calls = await collector.calls
        XCTAssertEqual(calls, ["first", "second"])
    }

    func testHandlerErrorPropagatesForRetrySemantics() async {
        var registry = DomainEventHandlerRegistry()
        registry.register(for: [.ledgerChanged]) { _ in
            throw NSError(domain: "test", code: 1)
        }
        do {
            try await registry.handle(DomainEvent(kind: .ledgerChanged, occurredAt: now, dedupeKey: "x"))
            XCTFail("处理器抛错必须向上抛（由运行时记为失败并保留重试）")
        } catch {
            // expected
        }
    }

    func testHasHandlersIsObservable() {
        var registry = DomainEventHandlerRegistry()
        XCTAssertFalse(registry.hasHandlers(for: .ledgerChanged))
        registry.register(for: [.ledgerChanged]) { _ in }
        XCTAssertTrue(registry.hasHandlers(for: .ledgerChanged))
        XCTAssertFalse(registry.hasHandlers(for: .goalChanged))
    }
}
