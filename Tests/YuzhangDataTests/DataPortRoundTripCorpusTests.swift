import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 18 轮 TDD：**数据出入口的完整往返语料**。
///
/// 两条出口（CSV、JSON 备份）× 一份"什么都有"的账本（外币/退款/转账/未分类/特殊字符/多账户）。
/// 断言的不只是条数，而是**重放后的余额与可展示字段全部一致**——
/// 条数对得上但金额/币种/方向错了，用户换机后才会发现，那时已经晚了。
final class DataPortRoundTripCorpusTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)
    private let cny = CurrencyCode.cny
    private let usd = CurrencyCode.usd

    private struct Fixture {
        let store: LedgerStore
        let cash: Account
        let bank: Account
        /// 美元账户：外币金额必须记进**币种匹配**的账户（账本会拒绝 CNY 账户收 USD）。
        let usdCard: Account
        let dining: CategoryRecord
    }

    private func makeFixture() async throws -> Fixture {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let cash = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000, isDefault: true)
        let bank = try await store.createAccount(name: "招商银行", type: .bank, currency: .cny)
        let usdCard = try await store.createAccount(name: "美元卡", type: .creditCard, currency: .usd)
        let dining = try await store.createCategory(name: "餐饮, 外食", kind: .expense)   // 名字里带逗号
        return Fixture(store: store, cash: cash, bank: bank, usdCard: usdCard, dining: dining)
    }

    /// 写入一份"什么都有"的账本。
    private func seed(_ f: Fixture) async throws {
        let rows: [(TransactionType, Int64, CurrencyCode, AccountID, AccountID?, CategoryID?, String?, TransactionSource)] = [
            (.expense, 3_500, cny, f.cash.id, nil, f.dining.id, "拿铁", .text),
            (.expense, 1_234_56, cny, f.bank.id, nil, nil, "没分类的大额", .manual),
            (.refund, 1_200, cny, f.cash.id, nil, f.dining.id, "退款", .text),
            (.income, 1_800_000, cny, f.bank.id, nil, nil, "工资", .text),
            (.transfer, 500_000, cny, f.bank.id, f.cash.id, nil, "取现", .manual),
            (.expense, 9_999, usd, f.usdCard.id, nil, nil, "USD 消费", .manual),             // 外币（记进美元账户）
            (.expense, 4_200, cny, f.cash.id, nil, f.dining.id, "备注含\"引号\"与,逗号", .text),
            (.expense, 100, cny, f.cash.id, nil, f.dining.id, "0.01 元", .manual),
        ]
        for (index, row) in rows.enumerated() {
            _ = try await f.store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("rt-\(index)"), type: row.0,
                amount: Money(unchecked: row.1, currency: row.2),
                accountID: row.3, destinationAccountID: row.4,
                occurredAt: ref.addingTimeInterval(Double(index) * 3_600),
                categoryID: row.5, note: row.6, source: row.7
            ))
        }
    }

    private func balance(_ store: LedgerStore, _ account: Account) async throws -> Int64 {
        let state = try FinancialStateEngine.replay(
            accounts: try await store.fetchAccounts(), events: try await store.fetchEvents(),
            ledgerVersion: try await store.currentLedgerVersion()
        )
        return state.balance(of: account.id)?.minorUnits ?? 0
    }

    // MARK: JSON 备份往返

    func testJSONBackupRoundTripPreservesEverything() async throws {
        let source = try await makeFixture()
        try await seed(source)
        let transactions = try await source.store.fetchTransactions()
        let accounts = try await source.store.fetchAccounts()
        let events = try await source.store.fetchEvents()
        let categoryNames = try await source.store.fetchCategories()
            .reduce(into: [CategoryID: String]()) { $0[$1.id] = $1.name }
        let data = try LedgerExporter.jsonBackup(
            accounts: accounts, transactions: transactions, events: events,
            exportedAt: ref, categoryNames: categoryNames
        )

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        let backup = try LedgerExporter.decodeBackup(data)
        let report = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
            categoryNames: backup.categoryNames ?? [:], merchantNames: backup.merchantNames ?? [:]
        )
        XCTAssertTrue(report.inconsistencies.isEmpty, report.inconsistencies.joined(separator: "；"))
        XCTAssertEqual(report.transactionsInserted, transactions.count)

        // 逐笔字段一致（金额/币种/方向/备注/分类/对方账户）
        let restored = try await target.fetchTransactions().sorted { $0.occurredAt < $1.occurredAt }
        let original = transactions.sorted { $0.occurredAt < $1.occurredAt }
        XCTAssertEqual(restored.count, original.count)
        for (lhs, rhs) in zip(original, restored) {
            XCTAssertEqual(lhs.id, rhs.id)
            XCTAssertEqual(lhs.amount.minorUnits, rhs.amount.minorUnits, "金额")
            XCTAssertEqual(lhs.amount.currency, rhs.amount.currency, "币种")
            XCTAssertEqual(lhs.type, rhs.type, "方向")
            XCTAssertEqual(lhs.note, rhs.note, "备注（含引号与逗号）")
            XCTAssertEqual(lhs.source, rhs.source, "来源")
            XCTAssertEqual(lhs.destinationAccountID, rhs.destinationAccountID, "转账对方")
            // 分类：按名字重连（ID 会变）
            if let categoryID = lhs.categoryID, let name = categoryNames[categoryID] {
                let expected = try await target.findCategory(named: name)?.id
                XCTAssertEqual(rhs.categoryID, expected, "分类应按名字重连到本机同一个")
            } else {
                XCTAssertNil(rhs.categoryID)
            }
        }

        // 余额逐账户一致（重放真值）
        for account in accounts {
            let after = try await balance(target, account)
            let before = try await balance(source.store, account)
            XCTAssertEqual(after, before, "账户 \(account.name) 的余额")
        }
    }

    // MARK: CSV 往返

    func testCSVExportImportRoundTripPreservesEverything() async throws {
        let source = try await makeFixture()
        try await seed(source)
        let transactions = try await source.store.fetchTransactions()
        let accounts = try await source.store.fetchAccounts()
        var categoryNames: [CategoryID: String] = [:]
        var accountNames: [AccountID: String] = [:]
        for account in accounts { accountNames[account.id] = account.name }
        for category in try await source.store.fetchCategories() { categoryNames[category.id] = category.name }

        let csv = LedgerExporter.csv(
            transactions: transactions, categoryNames: categoryNames, accountNames: accountNames
        )
        let preview = CSVImporter.preview(csv)
        XCTAssertTrue(preview.errors.isEmpty, "导出再导入不该有错行：\(preview.errors.map { $0.reason })")

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        _ = try await target.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let result = try await CSVImporter.confirm(rows: preview.valid, ledger: target, merchants: target, categories: target)
        XCTAssertTrue(result.failed.isEmpty, "\(result.failed.map { $0.reason })")
        XCTAssertEqual(result.imported, transactions.count, "每一笔都要导入（含转账与外币）")

        let restored = try await target.fetchTransactions().sorted { $0.occurredAt < $1.occurredAt }
        let original = transactions.sorted { $0.occurredAt < $1.occurredAt }
        // 跨库的身份键是**名字**（账户/分类 ID 在各自库里是随机的），所以按名字比对
        let sourceAccountNames = Dictionary(uniqueKeysWithValues: accounts.map { ($0.id, $0.name) })
        let targetAccountNames = try await target.fetchAccounts().reduce(into: [AccountID: String]()) { $0[$1.id] = $1.name }
        for (lhs, rhs) in zip(original, restored) {
            XCTAssertEqual(lhs.amount.minorUnits, rhs.amount.minorUnits, "金额（含 0.01 元与外币）")
            XCTAssertEqual(lhs.amount.currency, rhs.amount.currency, "币种")
            XCTAssertEqual(lhs.type, rhs.type, "方向")
            XCTAssertEqual(rhs.source, .importing, "CSV 导入的账目如实标注来源为「导入」")
            XCTAssertEqual(lhs.note, rhs.note, "备注（含引号与逗号）")
            // 账户与转账对方都要按名字复原（此前**一律记进默认账户**，多账户账本会被压平）
            XCTAssertEqual(targetAccountNames[rhs.accountID], sourceAccountNames[lhs.accountID],
                           "账户名要一致（ID 会变，名字是跨库的键）")
            if let destination = lhs.destinationAccountID {
                XCTAssertEqual(targetAccountNames[rhs.destinationAccountID ?? AccountID()],
                               sourceAccountNames[destination], "转账对方账户名")
            }
        }
    }

    /// 往返两遍不该翻倍（幂等）。
    func testCSVImportTwiceDoesNotDouble() async throws {
        let source = try await makeFixture()
        try await seed(source)
        let transactions = try await source.store.fetchTransactions()
        var names: [CategoryID: String] = [:]
        for category in try await source.store.fetchCategories() { names[category.id] = category.name }
        var accountNames: [AccountID: String] = [:]
        for account in try await source.store.fetchAccounts() { accountNames[account.id] = account.name }
        // 导出**必须带上账户名**：不带的话转账没有对方、外币也没法落到对应币种的账户
        // （这正是"导出缺列 → 导入必然失败"的那类问题，所以这条测试也顺带钉住它）
        let csv = LedgerExporter.csv(transactions: transactions, categoryNames: names, accountNames: accountNames)
        let preview = CSVImporter.preview(csv)

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        _ = try await target.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let first = try await CSVImporter.confirm(rows: preview.valid, ledger: target, merchants: target, categories: target)
        XCTAssertTrue(first.failed.isEmpty, "首次导入不该有失败：\(first.failed.map { $0.reason })")
        XCTAssertEqual(first.imported, transactions.count, "首次导入每一笔都要落库")
        let second = try await CSVImporter.confirm(rows: preview.valid, ledger: target, merchants: target, categories: target)
        XCTAssertEqual(second.imported, 0, "同一文件再导一次不该新增")
        XCTAssertEqual(second.accountsCreated, 0, "账户已存在，不该再建")
        let finalCount = try await target.fetchTransactions().count
        XCTAssertEqual(finalCount, transactions.count)
    }
}
