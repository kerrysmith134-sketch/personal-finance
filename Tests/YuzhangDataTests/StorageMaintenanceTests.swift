import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 存储维护：WAL checkpoint 与占用诊断。
/// 真实动机（实测发现）：WAL 会随每次启动持续增长且不受控（实测已到 2.3MB 并逐次变大），
/// 长期运行可能累积到很大；在退后台时做一次 TRUNCATE checkpoint 把 WAL 收回主库。
/// 注意：它与「冷启动慢」无关 —— 实测带 2.3MB WAL 的启动仍是 ~830ms，
/// 首次安装后第一次启动的 4.6s 来自冷页缓存，不是 WAL 重放。
final class StorageMaintenanceTests: XCTestCase {
    func testCheckpointOnFileDatabaseSucceeds() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "yz-ckpt-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appending(path: "test.sqlite").path

        let store = try LedgerStore(path: path)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        for index in 0..<50 {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("ckpt-\(index)"),
                type: .expense,
                amount: Money(unchecked: Int64(100 + index), currency: .cny),
                accountID: account.id,
                occurredAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(index)),
                source: .manual
            ))
        }

        let before = try await store.storageFootprint()
        XCTAssertGreaterThan(before.wal, 0, "写入后应产生 WAL")

        try await store.checkpoint()

        let after = try await store.storageFootprint()
        XCTAssertLessThan(after.wal, before.wal, "checkpoint(TRUNCATE) 后 WAL 应收缩")
        XCTAssertGreaterThan(after.main, 0)

        // checkpoint 不影响数据正确性：重放依然一致
        let accounts = try await store.fetchAccounts()
        let events = try await store.fetchEvents()
        let version = try await store.currentLedgerVersion()
        let state = try FinancialStateEngine.replay(accounts: accounts, events: events, ledgerVersion: version)
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, -Int64((0..<50).reduce(0) { $0 + (100 + $1) }),
                       "checkpoint 不得改变账本真值")
    }

    func testInMemoryStoreReportsZeroFootprint() async throws {
        let store = try LedgerStore(inMemory: true)
        let footprint = try await store.storageFootprint()
        XCTAssertEqual(footprint.main, 0)
        XCTAssertEqual(footprint.wal, 0)
        try await store.checkpoint()   // 内存库调用不应崩溃
    }
}
