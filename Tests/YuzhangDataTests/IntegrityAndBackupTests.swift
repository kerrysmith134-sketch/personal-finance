import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// 坏行隔离 + 迁移前备份（外部审阅 2026-10 抓到的两个数据完整性缺口）。
///
/// 共同的验收标准：
///   ✗ 不能 throw —— 一条坏行把整个账本读挂，用户只剩"接受损坏"或"清库"；
///   ✗ 不能静默 —— 坏时间戳落成"今天"会悄悄改变本月支出；
///   ✓ 跳过 + 计数（`integrityReport()`）+ 日志；升级前必须有完整快照可回退。
final class IntegrityAndBackupTests: XCTestCase {
    private var directory: String!
    private var path: String!
    private var store: LedgerStore!

    override func setUpWithError() throws {
        directory = NSTemporaryDirectory() + "yz-integrity-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        path = directory + "/led.sqlite"
        store = try LedgerStore(path: path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: directory)
    }

    /// 造一笔真实入账（走 12 步事务契约），返回账户 id。
    private func recordCashExpense(minor: Int64 = 4_500) async throws -> AccountID {
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000)
        let command = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("ik-\(UUID().uuidString)"),
            type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            accountID: account.id,
            destinationAccountID: nil,
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            source: .text
        )
        _ = try await store.record(command)
        return account.id
    }

    /// 直接改库（绕过领域层）——模拟"磁盘上的数据已经坏了"。
    private func corrupt(_ sql: String) throws {
        let db = try SQLiteDatabase(path: path)
        try db.execute(sql)
    }

    // MARK: - 坏行隔离

    /// 交易时间戳坏了：绝不能落成"今天"（会把历史账挪进本月），必须隔离并计数。
    func testCorruptTransactionTimestampIsQuarantinedNotSilentlyToday() async throws {
        _ = try await recordCashExpense()
        try corrupt("UPDATE transactions SET occurred_at = '不是日期'")

        let transactions = try await store.fetchTransactions()
        XCTAssertTrue(transactions.isEmpty, "坏行要被隔离，而不是带着伪造的今天时间戳混进来")
        let report = await store.integrityReport()
        XCTAssertEqual(report.skippedTransactions, 1, "实际：\(report)")
    }

    /// 坏账户行同样隔离；好行不受牵连（不能一条坏行把整个账本读挂）。
    func testOneCorruptRowDoesNotTakeDownTheRest() async throws {
        let good = try await recordCashExpense()
        try corrupt("INSERT INTO accounts (id, name, type, currency_code, initial_balance_minor, is_default, status, created_at, updated_at) "
                    + "VALUES ('不是uuid', '坏账户', 'cash', 'CNY', 0, 0, 'active', '2026-01-01T00:00:00Z', '2026-01-01T00:00:00Z')")

        let accounts = try await store.fetchAccounts()
        XCTAssertEqual(accounts.map(\.id), [good], "好账户必须还在")
        let report = await store.integrityReport()
        XCTAssertEqual(report.skippedAccounts, 1)
    }

    /// 重放路径（余额的来源）：坏事件行被隔离并计数，好事件照常重放。
    func testCorruptEventRowIsQuarantinedInReplayPath() async throws {
        _ = try await recordCashExpense()
        try corrupt("UPDATE economic_events SET occurred_at = '不是日期' WHERE id = "
                    + "(SELECT id FROM economic_events LIMIT 1)")

        let events = try await store.fetchEvents()
        XCTAssertTrue(events.isEmpty)
        let report = await store.integrityReport()
        XCTAssertEqual(report.skippedEvents, 1, "实际：\(report)")

        // 坏行被隔离后账本仍然可用：修好数据前记账不崩溃
        let account = try await store.createAccount(name: "另一个账户", type: .cash, currency: .cny, initialBalanceMinor: 100)
        XCTAssertEqual(account.name, "另一个账户")
    }

    // MARK: - 迁移前备份

    /// 升级（尤其 v11 这类不可逆重建表）前必须先有完整快照。
    /// 备份要含 WAL 里的数据 —— 所以用 `VACUUM INTO`（单条 SQL 的一致性快照），不是裸拷文件。
    func testBackupIsCreatedBeforeUpgradeAndContainsOldData() async throws {
        _ = try await recordCashExpense()

        // 把库压回 v10，再开一个 store —— 触发真实升级路径
        try corrupt("PRAGMA user_version = 10")
        let upgraded = try LedgerStore(path: path)

        // 升级后数据还在（迁移的既有契约），且备份文件存在
        let transactions = try await upgraded.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "升级不能丢数据")

        let backupPath = path + ".backup-v10"
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupPath), "升级前必须留下 v10 的快照")

        // 备份是**升级前**的样子：user_version=10、老表结构、那笔交易也在
        let backup = try SQLiteDatabase(path: backupPath)
        let version = try backup.scalarInt("PRAGMA user_version", column: "user_version")
        XCTAssertEqual(version, 10)
        let rows = try backup.rows("SELECT COUNT(*) AS v FROM transactions")
        XCTAssertEqual(rows.first?["v"]?.int, 1, "备份里要有升级前的那笔账")
    }

    /// 全新库（current == 0）不产生备份：没有"旧数据"可保护。
    func testFreshDatabaseSkipsBackup() throws {
        let freshPath = directory + "/fresh.sqlite"
        _ = try LedgerStore(path: freshPath)
        let backupPath = freshPath + ".backup-v0"
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupPath))
    }
}
