import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **对抗性 TDD · 第 10 轮**：导入确认的时序与逐行失败。
///
/// 导入的错法不是崩溃，而是**静默改坏数据**（备注被截断、失败行不报行号）。
///
/// **方法**：不手写 CSV（列结构容易写错，我为此浪费了两轮），
/// 而是**让 App 自己导出**（列一定正确），再定向改某一行/某个字段。
final class ImportSequencingTests: XCTestCase {
    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
    }

    /// 造一笔并导出成**格式正确**的 CSV。
    private func exportedCSV(
        _ records: [(note: String?, amountMinor: Int64, categoryName: String?)] = [(nil, 1_200, nil)]
    ) async throws -> String {
        let account = try await store.fetchAccounts()[0]
        let categories = try await store.fetchCategories()
        var transactions: [Transaction] = []
        for (index, record) in records.enumerated() {
            transactions.append(try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("exp-\(index)"), type: .expense,
                amount: Money(unchecked: record.amountMinor, currency: .cny),
                accountID: account.id,
                occurredAt: base.addingTimeInterval(Double(index) * 60),
                categoryID: record.categoryName.flatMap { name in
                    categories.first { $0.name == name }?.id
                },
                note: record.note, source: .manual
            )))
        }
        return LedgerExporter.csv(
            transactions: transactions,
            categoryNames: Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) }),
            accountNames: [account.id: account.name]
        )
    }

    private func freshStore() async throws -> LedgerStore {
        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        _ = try await target.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        return target
    }

    private func confirm(_ text: String, into target: LedgerStore) async throws -> ImportResult {
        try await CSVImporter.confirm(
            CSVImporter.preview(text), ledger: target, merchants: target, categories: target
        )
    }

    // MARK: 往返保真（导出 → 导入）

    /// **导出的文件必须能被自己导入**，且备注原样保留（含逗号）。
    func testExportedCSVRoundTripsWithCommaNote() async throws {
        let csv = try await exportedCSV([("拿铁, 少糖", 1_200, "餐饮")])
        let target = try await freshStore()
        let result = try await confirm(csv, into: target)
        XCTAssertEqual(result.failed.count, 0, "自导出文件不该有失败行：\(result.failed)")
        XCTAssertEqual(result.imported, 1)
        let restored = try await target.fetchTransactions()
        XCTAssertEqual(restored.first?.note, "拿铁, 少糖", "引号内的逗号必须原样保留")
        XCTAssertEqual(restored.first?.amount.minorUnits, 1_200)
    }

    /// 带**换行**的备注往返保真（不能被拆成两条记录）。
    func testExportedCSVRoundTripsWithNewlineNote() async throws {
        let csv = try await exportedCSV([("第一行\n第二行", 1_200, nil)])
        let target = try await freshStore()
        let result = try await confirm(csv, into: target)
        XCTAssertEqual(result.failed.count, 0, "\(result.failed)")
        XCTAssertEqual(result.imported, 1, "多行备注不该被当成两条")
        let restored = try await target.fetchTransactions()
        XCTAssertEqual(restored.first?.note, "第一行\n第二行")
    }

    /// 重复导入同一份 → 幂等（不翻倍、不报失败）。
    func testReimportIsIdempotent() async throws {
        let csv = try await exportedCSV([(nil, 1_200, nil), ("午饭", 2_000, "餐饮")])
        let target = try await freshStore()
        _ = try await confirm(csv, into: target)
        let second = try await confirm(csv, into: target)
        XCTAssertEqual(second.imported, 0, "第二次不该再导入")
        XCTAssertEqual(second.failed.count, 0, "重复不是失败：\(second.failed)")
        let afterSecond = try await target.fetchTransactions()
        XCTAssertEqual(afterSecond.count, 2)
    }

    // MARK: 逐行失败必须报**真实行号**

    /// 把某一行的金额改成非数字 → 该行失败、其余照常，且报**该文件行号**。
    func testBadAmountRowReportsItsFileLine() async throws {
        let csv = try await exportedCSV([(nil, 1_200, nil), (nil, 2_000, nil)])
        var lines = csv.components(separatedBy: "\n")
        // 第 1 行是表头；把第 2 行（第一条数据）的金额改坏
        guard lines.count >= 3 else { return XCTFail("导出行数不足：\(lines.count)") }
        let preview = CSVImporter.preview(csv)
        guard let header = lines.first else { return XCTFail("缺表头") }
        guard let amountIndex = header.components(separatedBy: ",").firstIndex(of: "amount") else {
            return XCTFail("导出里没有 amount 列")
        }
        var fields = lines[1].components(separatedBy: ",")
        guard amountIndex < fields.count else { return XCTFail("列数不符") }
        fields[amountIndex] = "abc"
        lines[1] = fields.joined(separator: ",")
        let broken = lines.joined(separator: "\n")
        _ = preview

        let brokenPreview = CSVImporter.preview(broken)
        XCTAssertEqual(brokenPreview.errors.count, 1, "应当只有一行报错：\(brokenPreview.errors)")
        XCTAssertEqual(brokenPreview.errors.first?.line, 2, "行号必须是文件里的真实行号（第 2 行）")
        // 另一行仍可导入
        let target = try await freshStore()
        let result = try await confirm(broken, into: target)
        XCTAssertEqual(result.imported, 1, "坏行不该拖垮好行")
    }

    /// 未知 type → 报行号，不静默导入。
    func testUnknownTypeReportsLine() async throws {
        let csv = try await exportedCSV([(nil, 1_200, nil)])
        var lines = csv.components(separatedBy: "\n")
        let header = lines[0].components(separatedBy: ",")
        guard let typeIndex = header.firstIndex(of: "type") else { return XCTFail("缺 type 列") }
        var fields = lines[1].components(separatedBy: ",")
        fields[typeIndex] = "nonsense"
        lines[1] = fields.joined(separator: ",")
        let preview = CSVImporter.preview(lines.joined(separator: "\n"))
        XCTAssertEqual(preview.errors.count, 1)
        XCTAssertEqual(preview.errors.first?.line, 2)
        XCTAssertTrue(preview.valid.isEmpty, "非法类型不能被当成有效行")
    }

    /// 缺必需列 → 整表一条错误（不刷屏）。
    func testMissingRequiredColumnIsOneError() {
        let preview = CSVImporter.preview("id,type,amount\n1,expense,12")
        XCTAssertEqual(preview.errors.count, 1, "缺列应当只报一条：\(preview.errors)")
        XCTAssertTrue(preview.valid.isEmpty)
    }

    /// 空文件 / 只有表头 → 不崩、不报错。
    func testEmptyAndHeaderOnlyAreSafe() async throws {
        let empty = CSVImporter.preview("")
        XCTAssertTrue(empty.valid.isEmpty)
        // 空文件报"缺表头"是**正确**行为；关键是**不刷屏**（最多一条）
        XCTAssertLessThanOrEqual(empty.errors.count, 1, "空文件不该刷出一堆错误")
        let target = try await freshStore()
        let csv = try await exportedCSV([])   // 只有表头
        let result = try await confirm(csv, into: target)
        XCTAssertEqual(result.imported, 0)
        XCTAssertEqual(result.failed.count, 0)
    }

    /// **BOM / CRLF（Excel、Windows 导出）**要能解析。
    func testBOMAndCRLFAreHandled() async throws {
        let csv = try await exportedCSV([(nil, 1_200, nil)])
        let windowsStyle = "\u{FEFF}" + csv.replacingOccurrences(of: "\n", with: "\r\n")
        let preview = CSVImporter.preview(windowsStyle)
        XCTAssertTrue(preview.errors.isEmpty, "BOM/CRLF 不该让整表失败：\(preview.errors)")
        XCTAssertEqual(preview.valid.count, 1)
        let target = try await freshStore()
        let result = try await confirm(windowsStyle, into: target)
        XCTAssertEqual(result.imported, 1)
        let windowsRestored = try await target.fetchTransactions()
        XCTAssertEqual(windowsRestored.first?.amount.minorUnits, 1_200)
    }

    /// 千分位金额（`1,234.56`）要按 1234.56 解析，不能吃成 1.00。
    func testThousandsSeparatorAmountIsParsedFully() async throws {
        let csv = try await exportedCSV([(nil, 123_456, "住房")])
        var lines = csv.components(separatedBy: "\n")
        let header = lines[0].components(separatedBy: ",")
        guard let amountIndex = header.firstIndex(of: "amount") else { return XCTFail("缺 amount 列") }
        var fields = lines[1].components(separatedBy: ",")
        fields[amountIndex] = "\"1,234.56\""
        lines[1] = fields.joined(separator: ",")
        let target = try await freshStore()
        _ = try await confirm(lines.joined(separator: "\n"), into: target)
        let restored = try await target.fetchTransactions()
        XCTAssertEqual(restored.first?.amount.minorUnits, 123_456,
                       "千分位不能被吃成 1 元（少 1000 倍）")
    }
}
