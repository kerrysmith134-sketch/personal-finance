import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 备份恢复：换手机 / 重装不丢数据（不依赖账号体系就能做到的第一步）。
/// 关键约束：按主键增量补齐、绝不覆盖已有记录、恢复后可重放、不一致要报告不隐藏。
final class BackupRestoreTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeSource() async throws -> (LedgerStore, Account) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        for index in 0..<5 {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("bk-\(index)"),
                type: index == 4 ? .income : .expense,
                amount: Money(unchecked: Int64(1_000 * (index + 1)), currency: .cny),
                accountID: account.id,
                occurredAt: ref.addingTimeInterval(Double(index) * 86_400),
                source: .manual
            ))
        }
        return (store, account)
    }

    func testExportThenRestoreIntoEmptyLedger() async throws {
        let (source, account) = try await makeSource()
        let accounts = try await source.fetchAccounts()
        let transactions = try await source.fetchTransactions()
        let events = try await source.fetchEvents()
        let data = try LedgerExporter.jsonBackup(accounts: accounts, transactions: transactions, events: events, exportedAt: ref)

        // 新设备（空账本）
        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        let backup = try LedgerExporter.decodeBackup(data)
        let report = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events
        )

        XCTAssertEqual(report.accountsInserted, accounts.count)
        XCTAssertEqual(report.transactionsInserted, transactions.count)
        XCTAssertEqual(report.eventsInserted, events.count)
        XCTAssertEqual(report.skippedTotal, 0)
        XCTAssertTrue(report.inconsistencies.isEmpty)

        // 恢复后重放结果与源库一致（账本真值完整迁移）
        let targetAccounts = try await target.fetchAccounts()
        let targetEvents = try await target.fetchEvents()
        let version = try await target.currentLedgerVersion()
        let state = try FinancialStateEngine.replay(accounts: targetAccounts, events: targetEvents, ledgerVersion: version)
        let sourceState = try FinancialStateEngine.replay(
            accounts: accounts, events: events, ledgerVersion: try await source.currentLedgerVersion()
        )
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, sourceState.balance(of: account.id)?.minorUnits)
    }

    /// 可重复执行：第二次恢复不产生重复，也不修改已有记录。
    func testRestoreIsIdempotent() async throws {
        let (source, _) = try await makeSource()
        let accounts = try await source.fetchAccounts()
        let transactions = try await source.fetchTransactions()
        let events = try await source.fetchEvents()

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        let first = try await target.restoreBackup(accounts: accounts, transactions: transactions, events: events)
        let second = try await target.restoreBackup(accounts: accounts, transactions: transactions, events: events)

        XCTAssertGreaterThan(first.insertedTotal, 0)
        XCTAssertEqual(second.insertedTotal, 0, "第二次不应再插入")
        XCTAssertEqual(second.skippedTotal, first.insertedTotal, "全部识别为已存在")

        let targetTransactions = try await target.fetchTransactions()
        XCTAssertEqual(targetTransactions.count, transactions.count, "不得出现重复交易")
    }

    /// 增量补齐：已存在部分记录时，只补缺失的（换机时旧备份导入新机的真实场景）。
    func testRestoreMergesMissingRecordsOnly() async throws {
        let (source, account) = try await makeSource()
        let accounts = try await source.fetchAccounts()
        let transactions = try await source.fetchTransactions()
        let events = try await source.fetchEvents()

        // 目标库先只放了同一账户 + 前两笔
        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        _ = try await target.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        try await target.restoreBackup(accounts: accounts, transactions: Array(transactions.prefix(2)), events: Array(events.prefix(2)))

        let report = try await target.restoreBackup(accounts: accounts, transactions: transactions, events: events)
        XCTAssertEqual(report.accountsExisting, accounts.count, "账户已存在则不重复插入")
        XCTAssertEqual(report.transactionsExisting, 2)
        XCTAssertEqual(report.transactionsInserted, transactions.count - 2, "只补缺失的 3 笔")
        let merged = try await target.fetchTransactions()
        XCTAssertEqual(merged.count, transactions.count)
        _ = account
    }

    /// 不一致要报告：事件引用了备份里不存在的账户。
    func testRestoreReportsInconsistencies() async throws {
        let (source, _) = try await makeSource()
        let accounts = try await source.fetchAccounts()
        let events = try await source.fetchEvents()

        let target = try LedgerStore(inMemory: true)
        let report = try await target.restoreBackup(accounts: [], transactions: [], events: events)
        XCTAssertFalse(report.inconsistencies.isEmpty, "引用不存在的账户必须报告，而不是静默接受")
        _ = accounts
    }
}
