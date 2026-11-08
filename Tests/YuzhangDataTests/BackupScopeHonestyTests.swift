import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 6 轮 TDD：**备份的"范围"必须与它的说法一致**。
///
/// 备份只含 `accounts / transactions / events`（账本真值）。
/// 但界面写的是"即可迁移"——而分类设置并不在备份里，于是换机后：
/// 交易还在，分类却对新库来说是**悬空 ID**（不报错、也不提示，用户只看到分类乱了）。
/// 这一轮把"迁移不完整"变成**可报告的事实**，并加测试钉住。
final class BackupScopeHonestyTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func sourceWithCategorizedTransactions() async throws -> (LedgerStore, [Transaction], [Account], [EconomicEvent]) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let coffee = try await store.createCategory(name: "咖啡", kind: .expense)
        for index in 0..<3 {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("scope-\(index)"),
                type: .expense,
                amount: Money(unchecked: 3_500, currency: .cny),
                accountID: account.id,
                occurredAt: ref.addingTimeInterval(Double(index) * 86_400),
                categoryID: coffee.id,
                source: .manual
            ))
        }
        return (store, try await store.fetchTransactions(), try await store.fetchAccounts(), try await store.fetchEvents())
    }

    /// 恢复进"只有默认分类"的新库：那 3 笔账的分类（咖啡）不存在 → 必须**报出来**。
    func testRestoreReportsDanglingCategoryReferences() async throws {
        let (_, transactions, accounts, events) = try await sourceWithCategorizedTransactions()

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()      // 新设备只有预置分类，没有用户的「咖啡」
        let report = try await target.restoreBackup(accounts: accounts, transactions: transactions, events: events)

        XCTAssertEqual(report.transactionsInserted, 3)
        XCTAssertEqual(report.danglingCategoryReferences, 3,
                       "3 笔账的分类在本机不存在，必须计数（否则用户只看到分类莫名其妙变了）")
        XCTAssertTrue(report.inconsistencies.contains { $0.contains("分类没能带过来") },
                      "要有一句人话解释：\(report.inconsistencies)")
        // 关键：旧备份（无分类信息）也必须**恢复成功**，只是这些账变成未分类。
        // 此前会因外键约束整批回滚（换机迁移等于不可用）。
        let restored = try await target.fetchTransactions()
        XCTAssertEqual(restored.count, 3, "账本真值必须先完整落库")
        XCTAssertTrue(restored.allSatisfy { $0.categoryID == nil },
                      "本机没有的分类要清空该列，而不是留悬空值")
    }

    /// v2 备份带分类名 → 恢复时按名字重建分类并**重连**，不再有悬空引用。
    func testV2BackupRelinksCategoriesByName() async throws {
        let (source, transactions, accounts, events) = try await sourceWithCategorizedTransactions()
        let names = try await source.fetchCategories()
            .reduce(into: [CategoryID: String]()) { $0[$1.id] = $1.name }
        let data = try LedgerExporter.jsonBackup(
            accounts: accounts, transactions: transactions, events: events,
            exportedAt: ref, categoryNames: names
        )
        let backup = try LedgerExporter.decodeBackup(data)

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()      // 新设备只有预置分类
        let report = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
            categoryNames: backup.categoryNames ?? [:]
        )

        XCTAssertEqual(report.danglingCategoryReferences, 0, "带名字就该能重连，不该报悬空")
        XCTAssertEqual(report.categoriesCreated, 1, "新设备上按名字重建了「咖啡」")
        // 关键：账目真的指到了新库的「咖啡」，而不是指向一个不存在的旧 ID
        let coffee = try await target.findCategory(named: "咖啡")
        let coffeeID = try XCTUnwrap(coffee?.id)
        let restored = try await target.fetchTransactions()
        XCTAssertEqual(restored.count, 3)
        XCTAssertTrue(restored.allSatisfy { $0.categoryID == coffeeID },
                      "恢复后每笔账都该指向本机的「咖啡」")
    }

    /// 不传名字时备份里就没有名字（老调用方行为不变）；传了就必须带上。
    func testBackupCarriesNamesOnlyWhenProvided() async throws {
        let (_, transactions, accounts, events) = try await sourceWithCategorizedTransactions()
        let bare = try LedgerExporter.jsonBackup(
            accounts: accounts, transactions: transactions, events: events, exportedAt: ref
        )
        XCTAssertFalse(String(data: bare, encoding: .utf8)!.contains("咖啡"),
                       "没传名字就不该凭空出现分类名")

        let coffee = try await LedgerExporter.decodeBackup(bare)
        XCTAssertEqual(coffee.schemaVersion, 4)   // v4 起带上个人化数据（标签/学到的词/小票拆分）
        XCTAssertNil(coffee.categoryNames)
    }

    /// **外键这条最要命**：`transactions.merchant_id` 也有外键。
    /// 旧备份带商户 ID 而本机没有该商户时，必须能恢复（清空该列 + 报告），而不是整批回滚。
    func testRestoreWithUnknownMerchantDoesNotFailTheWholeImport() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let merchant = try await store.upsertMerchant(name: "星巴克", categoryID: nil)
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("merchant-1"),
            type: .expense, amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account.id, occurredAt: ref, merchantID: merchant.id, source: .manual
        ))
        let transactions = try await store.fetchTransactions()
        let accounts = try await store.fetchAccounts()
        let events = try await store.fetchEvents()

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        // 不带商户名（模拟 v1 备份）
        let report = try await target.restoreBackup(accounts: accounts, transactions: transactions, events: events)

        XCTAssertEqual(report.transactionsInserted, 1, "带未知商户的账目也必须能恢复")
        XCTAssertEqual(report.danglingMerchantReferences, 1)
        // 与分类悬空同款：**必须有一句人话**。否则用户只看到"商户莫名其妙没了"，
        // 而报告里什么都没有——事实被计算了却没被上报（文档说"计数"，计数就得能看见）。
        XCTAssertTrue(report.inconsistencies.contains { $0.contains("商户没能带过来") },
                      "商户悬空要有一句人话解释：\(report.inconsistencies)")
        let restored = try await target.fetchTransactions()
        XCTAssertNil(restored.first?.merchantID, "本机没有的商户要清空，而不是留悬空外键")
    }

    /// v2：带商户名 → 按名字重建商户并重连。
    func testV2BackupRelinksMerchantsByName() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let merchant = try await store.upsertMerchant(name: "星巴克", categoryID: nil)
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("merchant-2"),
            type: .expense, amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account.id, occurredAt: ref, merchantID: merchant.id, source: .manual
        ))
        let data = try LedgerExporter.jsonBackup(
            accounts: try await store.fetchAccounts(), transactions: try await store.fetchTransactions(),
            events: try await store.fetchEvents(), exportedAt: ref,
            merchantNames: [merchant.id: "星巴克"]
        )
        let backup = try LedgerExporter.decodeBackup(data)

        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        let report = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
            categoryNames: backup.categoryNames ?? [:], merchantNames: backup.merchantNames ?? [:]
        )

        XCTAssertEqual(report.merchantsCreated, 1)
        XCTAssertEqual(report.danglingMerchantReferences, 0)
        let rebuilt = try await target.findMerchant(normalizedName: "星巴克")
        let restored = try await target.fetchTransactions()
        XCTAssertEqual(restored.first?.merchantID, rebuilt?.id, "商户要重连到本机新建的那个")
    }
}
