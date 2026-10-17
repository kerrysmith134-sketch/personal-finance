import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **备份必须覆盖"个人化数据"**（TDD）。
///
/// 背景：这个 App 的价值有相当一部分在**学到的东西**上——记住的说法、归属、报销状态、
/// 小票拆分。如果备份只装"账号/交易/事件"，换机后这些**全部丢失**，
/// 而**账目看起来完好**，所以没有任何人会发现问题（直到他发现"怎么全不认识了"）。
///
/// 这类缺口最危险的地方正是"静默"：备份成功、恢复成功、账目对得上，
/// 只有用户自己知道少了东西。
final class BackupPersonalizationTests: XCTestCase {
    /// 与导出器**同配置**的解码器：它用 `.iso8601` 编码日期，
    /// 裸 `JSONDecoder()` 会因 `exportedAt` 类型不符而解码失败（实测踩到）。
    static func decode(_ data: Data) throws -> LedgerExporter.Backup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(LedgerExporter.Backup.self, from: data)
    }

    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(_ amountMinor: Int64, note: String? = nil) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: base, note: note, source: .manual
        ))
    }

    // 1 · 报销状态是 `transactions` 的一列 → 应当随交易一起过去
    func testReimbursementStatusSurvivesBackupPayload() async throws {
        let transaction = try await record(200_000)
        try await store.setReimbursement(transactionID: transaction.id, status: .pending)

        let all = try await store.fetchTransactions()
        let data = try LedgerExporter.jsonBackup(
            accounts: try await store.fetchAccounts(), transactions: all,
            events: try await store.fetchEvents(), exportedAt: base
        )
        let restored = try Self.decode(data)
        XCTAssertEqual(restored.transactions.first?.reimbursement, .pending,
                       "报销状态是交易自身的属性，必须随备份过去")
    }

    // 2 · 归属也是交易的一列
    func testBeneficiaryAssignmentSurvivesBackupPayload() async throws {
        let tag = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(68_000)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: tag.id)

        let all = try await store.fetchTransactions()
        let data = try LedgerExporter.jsonBackup(
            accounts: try await store.fetchAccounts(), transactions: all,
            events: try await store.fetchEvents(), exportedAt: base
        )
        let restored = try Self.decode(data)
        XCTAssertEqual(restored.transactions.first?.beneficiaryTagID, tag.id,
                       "归属是交易自身的属性，必须随备份过去")
    }

    // 3 · **学到的东西**不在交易上，必须显式带上
    /// 这是本组最重要的一条：关键词学习、标签名、报销状态之外的"个人化"内容
    /// 都不在 `transactions` 里，所以**必须显式装进备份**，否则换机即丢。
    func testBackupDeclaresPersonalizationPayload() throws {
        // 用反射式断言（而不是硬编码字段名）来问"备份里有没有装个人化数据"：
        // 这样以后加字段忘了接线，这条会失败。
        let mirror = Mirror(reflecting: LedgerExporter.Backup(
            schemaVersion: 4, exportedAt: base, accounts: [], transactions: [], events: []
        ))
        let labels = Set(mirror.children.compactMap(\.label))
        XCTAssertTrue(labels.contains("personalization"),
                      "备份缺少个人化数据分组——换机后这部分会**静默丢失**。现有：\(labels.sorted())")

        // 分组内也要有那三类（否则字段在、内容永远是空）
        let inner = Mirror(reflecting: BackupPersonalization())
        let innerLabels = Set(inner.children.compactMap(\.label))
        for required in ["beneficiaryTags", "learnedKeywords", "categorySplits"] {
            XCTAssertTrue(innerLabels.contains(required),
                          "个人化分组缺少「\(required)」：\(innerLabels.sorted())")
        }
    }
}

// MARK: - 往返：备份 → 恢复（换机场景）

/// 备份是给人**换机**用的，所以必须验证"导出 → 导入"的往返，
/// 而不只是"payload 里有这个字段"。
final class BackupPersonalizationRoundTripTests: XCTestCase {
    private var source: LedgerStore!
    private var target: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        source = try LedgerStore(inMemory: true)
        target = try LedgerStore(inMemory: true)
        for store in [source!, target!] {
            try await store.seedDefaultCategories()
            _ = try await store.createAccount(
                name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
            )
        }
    }

    private func record(_ store: LedgerStore, _ amountMinor: Int64, key: String) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: base, source: .manual
        ))
    }

    /// **完整往返**：标签、学到的词、小票拆分在换机后都要回来。
    func testPersonalizationSurvivesAFullRoundTrip() async throws {
        // —— 源设备：建立个人化数据 ——
        let son = try await source.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(source, 128_600, key: "rt-1")
        try await source.setBeneficiary(transactionID: transaction.id, tagID: son.id)
        try await source.memorizeClass(keyword: "青桔滑板车", categoryName: "交通", sourceMerchant: "青桔")
        let daily = try await source.ensureCategory(named: "日用")
        try await source.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: daily.id, amountMinor: 128_600, itemNames: ["炒锅", "酱油"]),
        ])

        let payload = try await source.personalizationPayload()
        XCTAssertEqual(payload.beneficiaryTags.count, 1)
        XCTAssertFalse(payload.learnedKeywords.isEmpty)
        XCTAssertEqual(payload.categorySplits.count, 1)

        // —— 传输：走真实 JSON 编解码（换机就是走文件）——
        let data = try LedgerExporter.jsonBackup(
            accounts: try await source.fetchAccounts(), transactions: try await source.fetchTransactions(),
            events: try await source.fetchEvents(), exportedAt: base,
            categoryNames: [:], merchantNames: [:], ledgerVersion: 1, personalization: payload
        )
        let backup = try BackupPersonalizationTests.decode(data)

        // —— 目标设备：恢复 ——
        let report = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
            categoryNames: backup.categoryNames ?? [:], merchantNames: backup.merchantNames ?? [:],
            personalization: backup.personalization
        )

        // 标签回来了
        let tags = try await target.fetchBeneficiaryTags()
        XCTAssertEqual(tags.map(\.name), ["儿子"], "标签名要跨设备回来（ID 会变，名字不变）")
        // 学到的词回来了
        let learned = try await target.fetchLearnedClassKeywords()
        XCTAssertTrue(learned.contains { $0.keyword == "青桔滑板车" && $0.category == "交通" },
                      "学到的词要回来：\(learned)")
        // 小票拆分回来了（按幂等键关联，因为交易 ID 变了）
        // 恢复时沿用备份里的交易 ID，所以按 ID 就能找到那笔
        let targetTransactions = try await target.fetchTransactions()
        let restoredTransaction = try XCTUnwrap(
            targetTransactions.first { $0.id.rawValue == transaction.id.rawValue }
        )
        let splits = try await target.fetchCategorySplits(transactionID: restoredTransaction.id)
        XCTAssertEqual(splits.count, 1)
        XCTAssertEqual(splits.first?.amountMinor, 128_600)
        XCTAssertEqual(splits.first?.itemNames, ["炒锅", "酱油"])
        // 计数要如实报
        XCTAssertGreaterThanOrEqual(report.personalizationRestored, 3)
    }

    /// 归属（交易的一列）要跟着交易一起过去。
    func testBeneficiaryAssignmentOnTransactionSurvivesRoundTrip() async throws {
        let son = try await source.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(source, 68_000, key: "rt-2")
        try await source.setBeneficiary(transactionID: transaction.id, tagID: son.id)

        let data = try LedgerExporter.jsonBackup(
            accounts: try await source.fetchAccounts(), transactions: try await source.fetchTransactions(),
            events: try await source.fetchEvents(), exportedAt: base,
            personalization: try await source.personalizationPayload()
        )
        let backup = try BackupPersonalizationTests.decode(data)
        _ = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
            categoryNames: backup.categoryNames ?? [:], merchantNames: backup.merchantNames ?? [:],
            personalization: backup.personalization
        )

        let targetTransactions = try await target.fetchTransactions()
        let restored = try XCTUnwrap(
            targetTransactions.first { $0.id.rawValue == transaction.id.rawValue }
        )
        let tags = try await target.fetchBeneficiaryTags()
        let tagName = tags.first { $0.id == restored.beneficiaryTagID }?.name
        XCTAssertEqual(tagName, "儿子", "交易上的归属要指向恢复后的同名标签")
    }

    /// **旧备份（没有个人化字段）仍要能恢复**——不能因为新增字段就拒绝老文件。
    func testLegacyBackupWithoutPersonalizationStillRestores() async throws {
        let transaction = try await record(source, 2_500, key: "legacy-1")
        XCTAssertNotNil(transaction.id)
        let data = try LedgerExporter.jsonBackup(
            accounts: try await source.fetchAccounts(), transactions: try await source.fetchTransactions(),
            events: try await source.fetchEvents(), exportedAt: base
            // 刻意不传 personalization：模拟 v3 老备份
        )
        let backup = try BackupPersonalizationTests.decode(data)
        XCTAssertNil(backup.personalization, "老备份里没有这个字段")
        let report = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events,
            categoryNames: backup.categoryNames ?? [:], merchantNames: backup.merchantNames ?? [:],
            personalization: backup.personalization
        )
        XCTAssertEqual(report.transactionsInserted, 1, "老备份必须照常恢复账目")
        XCTAssertEqual(report.personalizationRestored, 0)
    }
}

// MARK: - 规律落地：**给交易加列后，每条路径都要带上它**

/// 这一轮**两次**踩到同一类错误：给 `transactions` 加了列（`reimbursement`、
/// `beneficiary_tag_id`），但某些写入/读取路径漏了它。
///
/// 症状都是**静默**的：没有编译错、没有运行时错，只是那个属性在某些路径上"消失"。
/// 所以把它变成**从 schema 派生**的检查——列名从迁移文件里读，不硬编码。
/// 以后再加列，这条会自动要求三处都跟上。
final class TransactionColumnCoverageTests: XCTestCase {

    private func repositoryRoot() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // YuzhangDataTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
    }

    /// 所有后来通过 `ALTER TABLE transactions ADD COLUMN` 加上的列名。
    private func addedTransactionColumns() throws -> [String] {
        let source = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/YuzhangData/Migrations.swift"),
            encoding: .utf8
        )
        let regex = try NSRegularExpression(
            pattern: "ALTER TABLE transactions ADD COLUMN\\s+([a-z_]+)"
        )
        let range = NSRange(source.startIndex..<source.endIndex, in: source)
        return regex.matches(in: source, range: range).compactMap { match in
            Range(match.range(at: 1), in: source).map { String(source[$0]) }
        }
    }

    /// **三个必到之处**：`INSERT` 列表、行读取映射、以及"编辑重记"要继承的属性。
    ///
    /// 为什么是这三处：前两处决定"这个列能不能被写入/读出"，
    /// 第三处决定"编辑一笔时它会不会被顺手抹掉"——这三处正是我踩过的坑。
    func testEveryAddedTransactionColumnIsCoveredInAllPaths() throws {
        let columns = try addedTransactionColumns()
        XCTAssertFalse(columns.isEmpty,
                       "没解析到任何 ALTER TABLE transactions 加列——正则或文件结构变了，请修测试")

        let ports = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/YuzhangData/LedgerStore+Ports.swift"),
            encoding: .utf8
        )
        let store = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/YuzhangData/LedgerStore.swift"),
            encoding: .utf8
        )
        // `INSERT INTO transactions (...)` 的列清单
        let insertStart = ports.range(of: "INSERT INTO transactions")
        let insertBody = insertStart.map { String(ports[$0.lowerBound...].prefix(600)) } ?? ""

        for column in columns {
            XCTAssertTrue(insertBody.contains(column),
                          "`\(column)` 没有出现在 `INSERT INTO transactions` 的列清单里——"
                            + "这条列在**记账时写不进去**（静默丢字段）")
            XCTAssertTrue(store.contains("\"\(column)\""),
                          "`\(column)` 没有出现在行读取映射里（`LedgerStore.transaction(from:)`）——"
                            + "这条列**读不出来**（写进去也白写）")
        }
    }

    /// **编辑重记**必须继承"不属于金额"的属性。
    ///
    /// 编辑走"冲销 + 重记一笔"，不显式传递就会**静默清掉**那些属性
    /// （实测踩到：归属与报销状态在编辑后消失）。
    func testAmendmentInheritsNonAmountAttributes() throws {
        let ports = try String(
            contentsOf: repositoryRoot().appendingPathComponent("Sources/YuzhangData/LedgerStore+Ports.swift"),
            encoding: .utf8
        )
        // 取 `amend` 函数体
        guard let start = ports.range(of: "public func amend(") else {
            return XCTFail("找不到 amend——结构变了，请修测试")
        }
        let body = String(ports[start.lowerBound...].prefix(8_000))
        for attribute in ["reimbursement", "beneficiaryTagID"] {
            XCTAssertTrue(body.contains("original.\(attribute)"),
                          "`amend` 没有从原记录继承 `\(attribute)`——"
                            + "用户只想改金额，却会**静默丢掉**它")
        }
    }
}
