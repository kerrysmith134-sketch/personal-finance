import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
import YuzhangShared
@testable import yuzhang

/// C-02 / A-09 回归：**读取失败不能被当成"空账本"。**
///
/// 修复前 `refresh()` 用 `(try? fetch…) ?? []` + `version ?? 0`，
/// 一次读取失败就会用"零余额 + 空账本"重建首页、结论与 Widget，
/// 下游 Safe-to-Spend / Decision / Ask 全被污染，而用户与日志都看不出来。
///
/// 这里用**真的故障注入**（把 transactions 表改名，让后续读取失败）验证：
/// 失败时状态被标记、上一份成功快照与版本都还在。
final class RefreshFailureTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        // 独立临时数据目录：不碰真实账本
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testRefreshKeepsLastSnapshotWhenReadFails() async throws {
        let model = AppModel()
        await model.bootstrap()

        let store = try XCTUnwrap(model.ledgerStoreForTesting(), "bootstrap 之后应有账本连接")
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("refresh-test-1"),
            type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account.id,
            occurredAt: Date(),
            source: .text
        ))

        await model.refresh()
        XCTAssertEqual(model.refreshState, .ready)
        let txCount = model.transactions.count
        XCTAssertGreaterThan(txCount, 0, "先有一份成功的快照")
        let versionBefore = model.ledgerVersion
        XCTAssertGreaterThan(versionBefore, 0)

        // 注入故障：表被改名 → 后续读取必然失败
        try await store.executeForTesting("ALTER TABLE transactions RENAME TO transactions_broken")

        await model.refresh()

        guard case .failed = model.refreshState else {
            return XCTFail("读取失败必须标记为 failed，实际 \(model.refreshState)")
        }
        XCTAssertEqual(model.transactions.count, txCount, "失败时保留上一份成功快照，不能变成空账本")
        XCTAssertEqual(model.ledgerVersion, versionBefore, "失败时不能把版本重置为 0")
    }

    /// B-39：账目明细（事件表）读取失败时，不能把资产负债表/净值历史静默变成空。
    @MainActor
    func testEventsLoadFailureKeepsPreviousEventsAndFlagsIncomplete() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("events-load-1"), type: .expense,
            amount: Money(unchecked: 2_500, currency: .cny),
            accountID: account.id, occurredAt: Date(), source: .manual
        ))
        await model.loadEventsIfNeeded()
        let loaded = model.cachedEvents.count
        XCTAssertGreaterThan(loaded, 0, "先成功加载一次事件表")

        try await store.executeForTesting("ALTER TABLE economic_events RENAME TO economic_events_broken")
        model.reloadEventsForTesting()

        await model.loadEventsIfNeeded()

        XCTAssertTrue(model.eventsLoadFailed, "读取失败必须被标记")
        XCTAssertEqual(model.cachedEvents.count, loaded, "失败时保留上一次成功的事件表，不能变空")
    }
}
