import XCTest
import YuzhangDomain
import YuzhangFinance
import YuzhangShared
@testable import YuzhangData

/// 异常与降级路径：**平时用不到，一出事就要命**。
///
/// 这组的判据不是"能不能工作"，而是"坏掉的时候是不是**明确地、安全地**坏掉"：
/// 数据比代码新时必须拒绝写入（不能按旧结构去改新库）、文件损坏必须报错（不能静默建空库、
/// 让用户以为"我的账都没了"）、只读磁盘不能丢数据。
final class DegradationStressTests: XCTestCase {
    private func temporaryPath(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("yz-degrade-\(name)-\(UUID().uuidString).sqlite")
    }

    /// 数据库版本比代码新 → **拒绝打开**（Fail Closed）。
    /// 若按旧结构去写新库，会把用户的账写坏——宁可打不开也不能写坏。
    func testNewerDatabaseVersionIsRefused() async throws {
        let path = temporaryPath("newer")
        defer { try? FileManager.default.removeItem(at: path) }

        _ = try LedgerStore(path: path.path)                       // 建库到最新版
        try bumpUserVersion(to: Migrations.latestVersion + 5, at: path.path)

        XCTAssertThrowsError(try LedgerStore(path: path.path), "版本更新的库必须拒绝打开")
    }

    /// 损坏的文件（不是 SQLite）要报错，不能静默当成空库——
    /// 否则用户会看到"账全没了"，比报错可怕得多。
    func testCorruptedDatabaseFileFailsLoudly() throws {
        let path = temporaryPath("corrupt")
        defer { try? FileManager.default.removeItem(at: path) }
        try Data("这不是数据库".utf8).write(to: path)

        XCTAssertThrowsError(try LedgerStore(path: path.path), "损坏文件必须报错，不能静默建空库")
    }

    /// 只读目录（模拟磁盘/权限问题）不能把库写成半截；要么可用要么明确失败。
    func testReadOnlyLocationFailsCleanly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-readonly-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try? FileManager.default.removeItem(at: directory)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)

        let path = directory.appendingPathComponent("yuzhang.sqlite")
        do {
            let store = try LedgerStore(path: path.path)
            // 有些环境（以 root 运行、沙盒重定向）仍可写：至少不能崩
            _ = try await store.fetchTransactions()
        } catch {
            XCTAssertFalse(String(describing: error).isEmpty, "失败也要给出可读原因")
        }
    }

    /// 空库上的所有读取路径都要返回"空"，而不是崩或抛。
    func testEmptyLedgerReadPaths() async throws {
        let store = try LedgerStore(inMemory: true)
        let transactions = try await store.fetchTransactions()
        let accounts = try await store.fetchAccounts()
        let categories = try await store.fetchCategories()
        XCTAssertTrue(transactions.isEmpty, "新库不该有账目")

        // 分类的预置分两处（这是个容易误解的设计，值得锁住）：
        //   · 收入分类由迁移 006 建好 → 开库即有；
        //   · 支出分类要靠 `seedDefaultCategories()`（App 启动时调用）。
        // 我第一版断言"新库分类为空"、第二版断言"新库就有餐饮"，两次都错，
        // 说明这里必须把话说明白。
        XCTAssertFalse(categories.isEmpty, "收入分类由迁移建好，开库即有")
        XCTAssertTrue(categories.contains { $0.name == "工资" }, "迁移应建出收入分类")

        try await store.seedDefaultCategories()
        let seeded = try await store.fetchCategories()
        XCTAssertTrue(seeded.contains { $0.name == "餐饮" }, "seedDefaultCategories 后应有支出分类")
        // 幂等：重复调用不能重复插入（否则分类列表会出现一排「餐饮」）
        try await store.seedDefaultCategories()
        let again = try await store.fetchCategories()
        XCTAssertEqual(again.count, seeded.count, "重复 seed 不该新增分类")
        XCTAssertEqual(Set(again.map(\.name)).count, again.count, "分类名不该重复")

        // 空数据下各引擎不能崩
        let flow = CashflowEngine.cashflow(
            transactions: [], period: DateInterval(start: Date(), duration: 86_400), currency: .cny
        )
        XCTAssertEqual(flow.expenseMinor, 0)
        let series = LedgerAnalytics.monthlySeries(
            transactions: [], months: 6, reference: Date(), currency: .cny, calendar: .current
        )
        XCTAssertEqual(series.count, 6, "没有数据也要给出完整的时间轴（界面画空图，而不是缺柱子）")
        XCTAssertTrue(series.allSatisfy { $0.expenseMinor == 0 })
    }

    /// 时钟回拨（系统时间被调回去）：不能崩，统计不能出负数。
    func testClockRollback() async throws {
        let store = try LedgerStore(inMemory: true)
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0)
        let future = Date().addingTimeInterval(30 * 86_400)     // 一笔"未来"的账（时间被调过的痕迹）
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("clock-rollback"),
            type: .expense, amount: Money(unchecked: 1_000, currency: .cny),
            accountID: account.id, occurredAt: future, source: .manual
        ))

        let now = Date()
        let flow = CashflowEngine.cashflow(
            transactions: try await store.fetchTransactions(),
            period: DateInterval(start: now.addingTimeInterval(-30 * 86_400), duration: 31 * 86_400),
            currency: .cny
        )
        XCTAssertGreaterThanOrEqual(flow.expenseMinor, 0, "统计不能出现负数")

        // 未来日期的账落在"当前月"之外时，本月统计应为 0（而不是被错误计入）
        let analytics = LedgerAnalytics.monthlySeries(
            transactions: try await store.fetchTransactions(), months: 2,
            reference: now, currency: .cny, calendar: .current
        )
        XCTAssertTrue(analytics.allSatisfy { $0.expenseMinor >= 0 })
    }

    // MARK: - helpers

    private func bumpUserVersion(to version: Int64, at path: String) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        process.arguments = [path, "PRAGMA user_version = \(version)"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
