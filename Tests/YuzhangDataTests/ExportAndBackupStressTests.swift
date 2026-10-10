import XCTest
import YuzhangDomain
import YuzhangFinance
import YuzhangShared
@testable import YuzhangData

/// 导出与备份的压力测试：**"数据能不能带走、能不能恢复"**。
///
/// 这组测试的价值在于它锁住的是一类**很容易被漏掉的同步问题**：
/// 领域模型加了字段（原始输入、小票图、转账对方），导出/恢复如果没跟着改，
/// 用户导出的文件就是残缺的，而且**不会报错**——等真出事（换机、丢数据）才发现。
final class ExportAndBackupStressTests: XCTestCase {
    private let reference = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, Account) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        return (store, account)
    }

    // MARK: - CSV

    /// CSV 必须带上"能追溯"的列：转账对方、原始输入、小票图。缺了就带不走。
    func testCSVCarriesTraceabilityColumns() async throws {
        let (store, account) = try await makeStore()
        let bank = try await store.createAccount(name: "招商银行", type: .bank, currency: .cny, initialBalanceMinor: 0)
        let transfer = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("csv-transfer"),
            type: .transfer,
            amount: Money(unchecked: 50_000, currency: .cny),
            accountID: bank.id, destinationAccountID: account.id,
            occurredAt: reference,
            rawInput: "转给妈妈 500",
            source: .text
        ))
        let receipt = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("csv-receipt"),
            type: .expense,
            amount: Money(unchecked: 4_823, currency: .cny),
            accountID: account.id, occurredAt: reference,
            rawInput: "小票 OCR 全文", receiptPath: "abc.jpg", source: .receipt
        ))

        let csv = LedgerExporter.csv(
            transactions: [transfer, receipt],
            accountNames: [bank.id: "招商银行", account.id: "现金"]
        )
        let lines = csv.split(separator: "\n")
        XCTAssertEqual(lines.count, 3, "表头 + 两笔")
        XCTAssertTrue(csv.contains("转给妈妈 500"), "转账的原始输入要能带走")
        XCTAssertTrue(csv.contains("招商银行"), "转出账户名要能带走")
        XCTAssertTrue(csv.contains("现金"), "转入账户名要能带走")
        XCTAssertTrue(csv.contains("abc.jpg"), "小票图片文件名要能带走")
        XCTAssertTrue(csv.contains("小票 OCR 全文"), "小票识别文本要能带走")
    }

    /// CSV 转义：备注里有逗号/引号/换行时不能把行结构冲掉（Excel 打开会错位）。
    func testCSVEscapesAwkwardCharacters() {
        let transaction = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny), occurredAt: reference,
            note: "含,逗号 和\"引号\" 还有\n换行",
            source: .manual
        )
        let csv = LedgerExporter.csv(transactions: [transaction])
        // 含特殊字符的字段必须**整段被引号包住**（按 CSV 规范：引号双写）。
        // 注意：不能用"按 \n 切行数"来判断——引号内的换行本身也是 \n，
        // 那种判据会把正确输出判成错（我第一版就这么写错了）。
        XCTAssertTrue(csv.contains("\"含,逗号 和\"\"引号\"\" 还有\n换行\""),
                      "含逗号/引号/换行的字段应整体加引号且引号双写，实际：\(csv)")
        // 值本身应可被还原
        XCTAssertTrue(csv.contains("含,逗号"))
    }

    /// 空账本导出：只有表头，不能崩、不能输出半行。
    func testEmptyLedgerExport() {
        let csv = LedgerExporter.csv(transactions: [])
        let lines = csv.split(separator: "\n")
        XCTAssertEqual(lines.count, 1, "空账本只应有表头")
        XCTAssertTrue(lines[0].contains("id"))
    }

    // MARK: - JSON 备份

    /// 备份 → 恢复到空库：字段必须一模一样（含今天新增的原始输入/小票图）。
    func testBackupRestorePreservesAllFields() async throws {
        let (source, account) = try await makeStore()
        let original = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("bk-1"),
            type: .expense,
            amount: Money(unchecked: 12_345, currency: .cny),
            accountID: account.id, occurredAt: reference,
            rawInput: "房贷还款 4823 每个月15号都还",
            receiptPath: "r-1.jpg",
            source: .receipt
        ))
        let accounts = try await source.fetchAccounts()
        let transactions = try await source.fetchTransactions()
        let events = try await source.fetchEvents()

        let data = try LedgerExporter.jsonBackup(
            accounts: accounts, transactions: transactions, events: events, exportedAt: reference
        )
        let backup = try LedgerExporter.decodeBackup(data)
        XCTAssertEqual(backup.transactions.count, transactions.count)

        let (target, _) = try await makeStore()
        let report = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events
        )
        XCTAssertEqual(report.transactionsInserted, transactions.count)
        XCTAssertTrue(report.inconsistencies.isEmpty, "不该有无法恢复的记录：\(report.inconsistencies)")

        let restored = try await target.fetchTransactions().first { $0.id == original.id }
        let value = try XCTUnwrap(restored)
        XCTAssertEqual(value.amount.minorUnits, 12_345)
        XCTAssertEqual(value.rawInput, "房贷还款 4823 每个月15号都还", "原始输入必须一起恢复（否则换机后追溯能力丢了）")
        XCTAssertEqual(value.receiptPath, "r-1.jpg")
        XCTAssertEqual(value.source, .receipt)
    }

    /// 恢复是幂等的：同一份备份导两次不会产生重复账目。
    func testRestoreIsIdempotent() async throws {
        let (source, account) = try await makeStore()
        _ = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("bk-2"), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny),
            accountID: account.id, occurredAt: reference, source: .manual
        ))
        let data = try LedgerExporter.jsonBackup(
            accounts: try await source.fetchAccounts(),
            transactions: try await source.fetchTransactions(),
            events: try await source.fetchEvents(),
            exportedAt: reference
        )
        let backup = try LedgerExporter.decodeBackup(data)
        let (target, _) = try await makeStore()

        let first = try await target.restoreBackup(accounts: backup.accounts, transactions: backup.transactions, events: backup.events)
        let second = try await target.restoreBackup(accounts: backup.accounts, transactions: backup.transactions, events: backup.events)
        XCTAssertEqual(first.transactionsInserted, 1)
        XCTAssertEqual(second.transactionsInserted, 0, "第二次恢复不该新增记录")
        XCTAssertEqual(second.transactionsExisting, 1)
        let count = try await target.fetchTransactions().count
        XCTAssertEqual(count, 1)
    }

    /// **向后兼容**：今天之前导出的备份（没有原始输入/小票图这两列）必须仍能恢复。
    /// 老用户导出的文件不能说"格式不对"，否则就是"我的数据打不开了"。
    func testOldBackupWithoutNewFieldsStillDecodes() throws {
        let transaction = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny), occurredAt: reference,
            note: "旧备份", source: .manual
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601   // 与备份一致（默认是数字时间戳，解不出来）
        let encoded = try encoder.encode([transaction])
        // 模拟旧版本：把新字段从 JSON 里删掉
        var array = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [[String: Any]])
        array[0].removeValue(forKey: "rawInput")
        array[0].removeValue(forKey: "receiptPath")
        let trimmed = try JSONSerialization.data(withJSONObject: array)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let restored = try decoder.decode([Transaction].self, from: trimmed)
        XCTAssertEqual(restored.count, 1, "缺新字段的旧备份必须能解出来")
        XCTAssertNil(restored[0].rawInput)
        XCTAssertNil(restored[0].receiptPath)
    }

    /// 损坏的备份文件要**明确报错**，不能静默恢复一半。
    func testCorruptedBackupThrowsLoudly() {
        let garbage = Data("{ 这不是 JSON".utf8)
        XCTAssertThrowsError(try LedgerExporter.decodeBackup(garbage))
        let emptyJSON = Data("{}".utf8)
        XCTAssertThrowsError(try LedgerExporter.decodeBackup(emptyJSON), "缺少必要字段应报错")
    }

    /// 恢复时不覆盖已有记录（本地改过的账不能被备份里的旧值悄悄改回去）。
    func testRestoreDoesNotOverwriteExisting() async throws {
        let (store, account) = try await makeStore()
        let transaction = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("bk-3"), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny),
            accountID: account.id, occurredAt: reference, source: .manual
        ))
        // 本地改金额（冲销重记会换 id，所以这里直接构造"备份里的旧值"）
        var stale = transaction
        stale.amount = Money(unchecked: 9_999, currency: .cny)

        let report = try await store.restoreBackup(accounts: [], transactions: [stale], events: [])
        XCTAssertEqual(report.transactionsInserted, 0)
        XCTAssertEqual(report.transactionsExisting, 1)
        let reloaded = try await store.fetchTransactions().first { $0.id == transaction.id }
        XCTAssertEqual(reloaded?.amount.minorUnits, 1_000, "已有记录不该被备份里的旧值覆盖")
    }
}
