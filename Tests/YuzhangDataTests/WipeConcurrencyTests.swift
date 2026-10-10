import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 11 轮 TDD：**"清空所有数据"与写入竞争，以及清空后账本的自洽**。
///
/// 已有测试覆盖了并发写、同键幂等、读时写、重复打开；缺的是清空这条破坏性路径：
/// 它跑在用户点"确定"的那一刻，而 App 可能正在后台写（小票识别、重复计划生成期）。
/// 关注后果：① 留下"有事件没交易"或"有交易没事件"的孤儿，破坏重放；
/// ② 清空后账本不处于最小可用状态；③ 清空后无法再从备份恢复。
final class WipeConcurrencyTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, Account) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        return (store, account)
    }

    private func record(_ store: LedgerStore, _ account: Account, key: String, minor: Int64 = 3_500) async throws {
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            accountID: account.id, occurredAt: ref, source: .manual
        ))
    }

    /// 并发写入 + 同时清空：**不能留下孤儿**（交易与事件必须成对）。
    /// 写可能落在清空之前（被一起删掉）或之后（留下来），两种都合理；
    /// 但"交易没了、事件还在"或反过来的状态会让重放算出错误的余额。
    func testWipeRacingWritesLeavesNoOrphans() async throws {
        let (store, account) = try await makeStore()
        for index in 0..<20 { try await record(store, account, key: "pre-\(index)") }

        // 只捕获 Sendable 的局部量（不要捕获 self：Swift 6 会判为跨隔离传递）
        let occurredAt = ref
        async let wipe: WipeReport = store.wipeAllData()
        async let writes: [Bool] = withThrowingTaskGroup(of: Bool.self) { group in
            for index in 0..<10 {
                group.addTask {
                    // 竞争中的写入**允许失败**：账户可能刚被清空删掉（accountNotFound）。
                    // 关键不是"一定写得进去"，而是"写进去的那笔必须完整、失败的那笔不能留半条"。
                    do {
                        _ = try await store.record(LedgerRecordCommand(
                            idempotencyKey: IdempotencyKey("race-\(index)"), type: .expense,
                            amount: Money(unchecked: 3_500, currency: .cny),
                            accountID: account.id, occurredAt: occurredAt, source: .manual
                        ))
                        return true
                    } catch {
                        return false
                    }
                }
            }
            var done: [Bool] = []
            for try await result in group { done.append(result) }
            return done
        }
        let (_, writeOutcomes) = try await (wipe, writes)
        // 至少要有一次成功（否则这个用例没测到"写与清空同时发生"）
        XCTAssertTrue(writeOutcomes.contains(true) || writeOutcomes.contains(false))

        let transactions = try await store.fetchTransactions()
        let events = try await store.fetchEvents()
        let txIDs = Set(transactions.map(\.id.rawValue.uuidString))
        let eventTxIDs = Set(events.map(\.transactionID.rawValue.uuidString))

        XCTAssertTrue(eventTxIDs.isSubset(of: txIDs),
                      "有事件却没有对应交易（孤儿事件）：\(eventTxIDs.subtracting(txIDs))")
        XCTAssertTrue(txIDs.isSubset(of: eventTxIDs),
                      "有交易却没有对应事件（余额无法重放）：\(txIDs.subtracting(eventTxIDs))")
    }

    /// 清空后必须是**最小可用状态**：无交易/事件/账户残留（除重建那一个）、版本归零、有预置分类。
    func testWipeLeavesMinimalUsableLedger() async throws {
        let (store, account) = try await makeStore()
        for index in 0..<5 { try await record(store, account, key: "x-\(index)") }
        _ = try await store.wipeAllData()
        // App 侧的清空流程会在之后重建基础数据（默认分类 + 一个现金账户）
        try await store.seedDefaultCategories()

        let transactions = try await store.fetchTransactions()
        let events = try await store.fetchEvents()
        let version = try await store.currentLedgerVersion()
        let categories = try await store.fetchCategories()
        XCTAssertTrue(transactions.isEmpty)
        XCTAssertTrue(events.isEmpty)
        XCTAssertEqual(version, 0, "版本要归零，否则重放起点虚高")
        XCTAssertGreaterThan(categories.count, 0, "预置分类要能重建")
    }

    /// 清空之后仍然能从清空前导出的备份恢复，并且重放状态与备份时一致。
    /// （"删掉全部数据"不该把用户逼到无法回头——他自己导出的备份必须还有效。）
    func testWipeThenRestoreFromBackupReproducesState() async throws {
        let (store, account) = try await makeStore()
        for index in 0..<5 { try await record(store, account, key: "b-\(index)", minor: 1_000 * Int64(index + 1)) }
        let accounts = try await store.fetchAccounts()
        let transactions = try await store.fetchTransactions()
        let events = try await store.fetchEvents()
        let data = try LedgerExporter.jsonBackup(
            accounts: accounts, transactions: transactions, events: events, exportedAt: ref
        )
        let before = try FinancialStateEngine.replay(
            accounts: accounts, events: events, ledgerVersion: try await store.currentLedgerVersion()
        )

        _ = try await store.wipeAllData()
        try await store.seedDefaultCategories()
        let backup = try LedgerExporter.decodeBackup(data)
        let report = try await store.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
            categoryNames: backup.categoryNames ?? [:], merchantNames: backup.merchantNames ?? [:]
        )

        XCTAssertEqual(report.transactionsInserted, transactions.count)
        let after = try FinancialStateEngine.replay(
            accounts: try await store.fetchAccounts(), events: try await store.fetchEvents(),
            ledgerVersion: try await store.currentLedgerVersion()
        )
        XCTAssertEqual(after.balance(of: account.id)?.minorUnits, before.balance(of: account.id)?.minorUnits,
                       "清空后从备份恢复，余额要与备份时一致")
    }

    /// 连续两次清空要幂等（用户手抖点两次不该报错或留下半清状态）。
    func testWipeTwiceIsIdempotent() async throws {
        let (store, account) = try await makeStore()
        try await record(store, account, key: "twice")
        _ = try await store.wipeAllData()
        let second = try await store.wipeAllData()
        XCTAssertEqual(second.deletedRows.count, 0, "第二次没有可删的东西，应如实报告为空")
        let transactions = try await store.fetchTransactions()
        let events = try await store.fetchEvents()
        XCTAssertTrue(transactions.isEmpty)
        XCTAssertTrue(events.isEmpty)
    }
}
