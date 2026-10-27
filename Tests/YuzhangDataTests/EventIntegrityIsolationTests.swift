import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// P0-2 读取路径：历史坏事件必须被**隔离并分类上报**，
/// 绝不能被静默改写成 `.adjustment`（那等于把"读不懂的交易"变成"一笔改余额的校准"）。
final class EventIntegrityIsolationTests: XCTestCase {
    private var store: LedgerStore!
    private var account: Account!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000
        )
    }

    private func recordOne(key: String = "iso-1") async throws -> YuzhangDomain.Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny), accountID: account.id,
            occurredAt: ref, source: .manual
        ))
    }

    func testUnknownEventTypeIsQuarantinedNotTreatedAsAdjustment() async throws {
        let tx = try await recordOne()
        try await store.executeForTesting(
            "UPDATE economic_events SET event_type = 'mystery' WHERE transaction_id = ?",
            [.text(tx.id.rawValue.uuidString)]
        )

        let events = try await store.fetchEvents()
        XCTAssertTrue(events.isEmpty, "未知类型的事件不能参与重放")
        XCTAssertFalse(
            events.contains { $0.type == .adjustment },
            "绝不能被改写成 adjustment（那会悄悄改余额）"
        )

        let report = await store.integrityReport()
        XCTAssertEqual(report.unknownEventTypes, 1, "必须分类上报，而不是静默丢弃")
        XCTAssertEqual(report.skippedEvents, 1)
    }

    func testEventWithoutEffectsIsQuarantined() async throws {
        let tx = try await recordOne(key: "iso-2")
        try await store.executeForTesting(
            "DELETE FROM economic_effects WHERE event_id IN (SELECT id FROM economic_events WHERE transaction_id = ?)",
            [.text(tx.id.rawValue.uuidString)]
        )

        let events = try await store.fetchEvents()
        XCTAssertTrue(events.isEmpty, "没有效应的事件不能当成零效应事件参与重放")
        let report = await store.integrityReport()
        XCTAssertEqual(report.eventsWithoutEffects, 1)
    }

    /// 正常事件不受影响（新门禁不能把好数据也挡了）。
    func testValidEventStillReadsBack() async throws {
        _ = try await recordOne(key: "iso-3")
        let events = try await store.fetchEvents()
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.type, .expense)
        let report = await store.integrityReport()
        XCTAssertEqual(report.total, 0, "干净数据不应产生任何隔离")
    }
}
