import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
@testable import yuzhang

/// 阶段 L 之后：一致读已经带回事件表，App 不应再单独全量读一次。
/// 这条测试确认"刷新后事件就在内存里"，且"账本页的兜底补读"仍可用。
final class RefreshEventsConsistencyTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-events-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testRefreshBringsEventsIntoMemory() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("events-1"), type: .expense,
            amount: Money(unchecked: 2_500, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .text
        ))
        await model.refresh()

        XCTAssertTrue(model.eventsLoaded, "刷新（一致读）后事件应已就绪")
        XCTAssertFalse(model.cachedEvents.isEmpty, "事件应随刷新进入内存，不必等账本页")
        XCTAssertFalse(model.eventsLoadFailed)
        let expected = try await store.fetchEvents()
        XCTAssertEqual(model.cachedEvents.count, expected.count)

        // 账本页的兜底：缓存已在时 `loadEventsIfNeeded()` 不做任何 IO，且不破坏已有数据
        model.reloadEventsForTesting()
        await model.loadEventsIfNeeded()
        XCTAssertFalse(model.cachedEvents.isEmpty, "已有事件时不该被清空")
        XCTAssertFalse(model.eventsLoadFailed)
    }
}
