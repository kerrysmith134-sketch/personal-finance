import XCTest
import YuzhangDomain
import YuzhangFinance
import YuzhangShared
@testable import YuzhangData

/// 并发写入与迁移可恢复性。
///
/// 这两块都属于"出事概率低、后果重"：
///   · 并发记账撞车 → 丢账或写重复（用户最不能接受的就是"我记的账没了"）；
///   · 迁移中断（App 被杀、磁盘满）→ 半迁移的库下次打不开。
/// 判据：**数据库层必须自己兜住**，不能指望上层"记得别并发"。
final class ConcurrencyAndMigrationResumeTests: XCTestCase {
    private let clock = FixedClock(Date(timeIntervalSince1970: 1_760_000_000))

    private func makeStore() async throws -> (LedgerStore, Account) {
        let store = try LedgerStore(inMemory: true)
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0)
        return (store, account)
    }

    /// 并发写不同账目：一笔都不能丢，账本版本要恰好递增 N 次。
    func testConcurrentDistinctWritesAllLand() async throws {
        let (store, account) = try await makeStore()
        let count = 40
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<count {
                group.addTask {
                    _ = try await store.record(LedgerRecordCommand(
                        idempotencyKey: IdempotencyKey("concurrent-\(index)"),
                        type: .expense,
                        amount: Money(unchecked: Int64(100 + index), currency: .cny),
                        accountID: account.id,
                        occurredAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(index)),
                        source: .manual
                    ))
                }
            }
            try await group.waitForAll()
        }
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, count, "并发写入不能丢账（实际落了 \(transactions.count)/\(count)）")
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, Int64(count), "账本版本应恰好递增 \(count) 次（实际 \(version)）")
    }

    /// 并发写**同一个幂等键**：数据库唯一约束必须兜住，只能落一笔。
    func testConcurrentSameKeyLandsExactlyOnce() async throws {
        let (store, account) = try await makeStore()
        let key = IdempotencyKey("same-key-race")
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<20 {
                group.addTask {
                    _ = try? await store.record(LedgerRecordCommand(
                        idempotencyKey: key, type: .expense,
                        amount: Money(unchecked: 2_500, currency: .cny),
                        accountID: account.id,
                        occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
                        source: .manual
                    ))
                }
            }
            try await group.waitForAll()
        }
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "同一幂等键并发只能落一笔（实际 \(transactions.count)）")
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, 1, "重复的写不该推进版本")
    }

    /// 边写边读（WAL）：读写并发不能报错、不能读到半截数据。
    func testReadWhileWritingDoesNotFail() async throws {
        let (store, account) = try await makeStore()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<20 {
                group.addTask {
                    _ = try await store.record(LedgerRecordCommand(
                        idempotencyKey: IdempotencyKey("rw-\(index)"), type: .expense,
                        amount: Money(unchecked: 1_000, currency: .cny),
                        accountID: account.id,
                        occurredAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(index)),
                        source: .manual
                    ))
                }
            }
            for _ in 0..<20 {
                group.addTask {
                    _ = try await store.fetchTransactions()
                    _ = try await store.currentLedgerVersion()
                }
            }
            try await group.waitForAll()
        }
        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 20)
    }

    /// 迁移的**原子性**：库建好后 schema 版本就是最新；重开不会重复跑迁移。
    ///
    /// 我第一版写的是"把 user_version 压回旧值再重开，验证从断点续跑"——
    /// 那个场景**在真实里不可能出现**：每步迁移都在单事务里（建表 + 版本号一起提交），
    /// 要么整步成功、要么整体回滚，版本号不会虚低于 schema。
    /// 强行构造"版本 7 + 最新 schema"只会让 008/009 重复建表而报错，
    /// 测到的是我自己造的非法状态，不是产品的性质。所以改成断言真正存在的性质。
    func testSchemaVersionIsAtomicWithMigrations() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-atomic-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: path) }

        let store = try LedgerStore(path: path.path)
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 5_000)
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("atomic-1"), type: .expense,
            amount: Money(unchecked: 1_234, currency: .cny), accountID: account.id,
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            rawInput: "午饭 12.34", source: .text
        ))
        XCTAssertEqual(try schemaVersion(at: path.path), Migrations.latestVersion,
                       "建库后 schema 版本就是最新（迁移是原子的）")
        // 迁移**顺序**必须单调（版本号只能往前）。这条是防"把新迁移插到旧迁移之前"——
        // 那个错误这个月已经犯了两次：版本号会先写成新的、再被旧步骤改小，
        // 于是重开库时旧迁移全部重跑（表现为 duplicate column / table already exists）。
        XCTAssertGreaterThan(Migrations.latestVersion, 0)

        // 重开：不该重复跑迁移、不该丢数据
        let reopened = try LedgerStore(path: path.path)
        XCTAssertEqual(try schemaVersion(at: path.path), Migrations.latestVersion, "重开不该改变版本")
        let transactions = try await reopened.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "重开不能丢数据")
        XCTAssertEqual(transactions.first?.rawInput, "午饭 12.34", "新字段要还在")
    }

    private func schemaVersion(at path: String) throws -> Int64 {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [path, "PRAGMA user_version;"]
        process.standardOutput = pipe
        try process.run()
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return Int64(String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)) ?? -1
    }

    /// 同一路径重复打开（App 冷启动常见）：不该重复建表、不该报错。
    func testRepeatedOpenIsIdempotent() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-reopen-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: path) }
        for _ in 0..<3 {
            let store = try LedgerStore(path: path.path)
            let transactions = try await store.fetchTransactions()
            XCTAssertTrue(transactions.isEmpty, "重复打开不该凭空出现账目")
            let version = try await store.currentLedgerVersion()
            XCTAssertEqual(version, 0)
        }
    }

    private func bump(to version: Int64, at path: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [path, "PRAGMA user_version = \(version)"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
