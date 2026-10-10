import XCTest
@testable import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// CSV 导入（冻结链路 Parse→Validate→Preview→Confirm→LedgerCommand）：
/// 导出→导入往返、幂等重导入、坏行报告、注入载荷安全。
final class ImporterTests: XCTestCase {
    private func makeStore() async throws -> LedgerStore {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true)
        return store
    }

    private func makePipeline(_ store: LedgerStore) -> RecordPipeline {
        RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)),
            fx: FixedRateFXProvider(["JPY-CNY": 0.05])
        )
    }

    /// 导出 → 导入往返：金额/备注/类型/分类一致；再导入一次零新增（幂等）。
    func testExportImportRoundtripIsIdempotent() async throws {
        let source = try await makeStore()
        let sourcePipeline = makePipeline(source)
        let inputs = ["咖啡 35", "工资到账 15000", "在北京买了个包 12000 日元"]
        for input in inputs {
            let draft = try await sourcePipeline.draft(from: input)
            _ = try await sourcePipeline.confirm(draft, rawInput: input, source: .text)
        }
        var merchantNames: [MerchantID: String] = [:]
        var categoryNames: [CategoryID: String] = [:]
        let sourceStore = source
        for tx in try await sourceStore.fetchTransactions() {
            if let mid = tx.merchantID {
                merchantNames[mid] = try await sourceStore.findMerchant(id: mid)?.name
            }
            if let cid = tx.categoryID {
                categoryNames[cid] = try await sourceStore.findCategoryName(cid)
            }
        }
        let csv = LedgerExporter.csv(
            transactions: try await sourceStore.fetchTransactions(),
            merchantNames: merchantNames,
            categoryNames: categoryNames
        )

        // 导入到全新账本
        let target = try await makeStore()
        let preview = CSVImporter.preview(csv)
        XCTAssertTrue(preview.errors.isEmpty, "errors: \(preview.errors)")
        XCTAssertEqual(preview.valid.count, 3)
        let result = try await CSVImporter.confirm(preview, ledger: target, merchants: target, categories: target, fx: FixedRateFXProvider(["JPY-CNY": 0.05]))
        XCTAssertTrue(result.failed.isEmpty, "failed: \(result.failed)")
        XCTAssertEqual(result.imported, 3)

        let imported = try await target.fetchTransactions()
        XCTAssertEqual(imported.count, 3)
        // 再导入同一文件：零新增（幂等键 import:<id>）
        let second = try await CSVImporter.confirm(preview, ledger: target, merchants: target, categories: target)
        XCTAssertEqual(second.imported, 0)
        let finalCount = try await target.fetchTransactions().count
        XCTAssertEqual(finalCount, 3)
    }

    /// 坏行不中断：逐行报告错误，好行照常导入。
    func testMalformedRowsReportedNotFatal() async throws {
        let csv = """
        \(CSVImporter.header)
        11111111-1111-1111-1111-111111111111,expense,25.00,CNY,2026-10-01T12:00:00Z,咖啡,咖啡饮品,,text,active,confirmed
        bad-id,expense,25.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed
        22222222-2222-2222-2222-222222222222,expense,-5.00,CNY,2026-10-01T12:00:00Z,,,,text,active,confirmed
        33333333-3333-3333-3333-333333333333,expense,10.00,CNY,2026-10-02T12:00:00Z,,,,text,deleted,confirmed
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 1)
        XCTAssertEqual(preview.errors.count, 2)
        XCTAssertEqual(preview.skippedInactive, 1)

        let store = try await makeStore()
        let result = try await CSVImporter.confirm(preview, ledger: store, merchants: store, categories: store)
        XCTAssertEqual(result.imported, 1)
        let stored = try await store.fetchTransactions().count
        XCTAssertEqual(stored, 1)
    }

    /// 注入载荷在 CSV 里也按 Data 处理：字段含引号/分号/SQL 均原样入库。
    func testSQLPayloadInCSVSafe() async throws {
        let csv = """
        \(CSVImporter.header)
        44444444-4444-4444-4444-444444444444,expense,35.00,CNY,2026-10-01T12:00:00Z,"evil"", DROP TABLE x","咖啡饮品","x""); DELETE FROM transactions;--",text,active,confirmed
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 1, "errors: \(preview.errors)")
        let store = try await makeStore()
        let result = try await CSVImporter.confirm(preview, ledger: store, merchants: store, categories: store)
        XCTAssertEqual(result.imported, 1)
        let txs = try await store.fetchTransactions()
        XCTAssertEqual(txs.count, 1)
        XCTAssertEqual(txs.first?.note, "x\"); DELETE FROM transactions;--", "载荷按数据原样存储")
        XCTAssertEqual(txs.first?.merchantID != nil, true)
    }

    /// 表头缺必需列 → 直接拒绝，并**说清缺哪一列**（只说"表头不符"用户无从下手）。
    func testWrongHeaderRejected() {
        let preview = CSVImporter.preview("a,b,c\n1,2,3")
        let reason = preview.errors.first?.reason ?? ""
        XCTAssertTrue(reason.contains("缺少必需的列"), "实际：\(reason)")
        XCTAssertTrue(reason.contains("amount"), "要指出缺了哪些列：\(reason)")
        XCTAssertFalse(preview.isValid)
    }

    /// 列顺序变化、或多出未知列，都应该照常导入（按列名解析的意义就在这）。
    func testHeaderTolerettatesReorderingAndExtraColumns() {
        let header = "note,id,type,amount,currency,occurred_at,financial_status,source,未知列"
        let id = UUID().uuidString
        let row = "午饭,\(id),expense,25.00,CNY,2026-10-20T04:00:00Z,active,text,x"
        let preview = CSVImporter.preview("\(header)\n\(row)")
        XCTAssertTrue(preview.isValid, "错误：\(preview.errors)")
        XCTAssertEqual(preview.valid.count, 1)
        XCTAssertEqual(preview.valid.first?.amountMinor, 2_500)
        XCTAssertEqual(preview.valid.first?.note, "午饭")
    }
}
