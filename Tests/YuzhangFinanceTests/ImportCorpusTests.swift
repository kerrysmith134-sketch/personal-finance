import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData
@testable import YuzhangFinance

/// 第 14 轮 TDD：**CSV 导入的边界语料**。
///
/// 这条路径直接往用户账本写数据，错误代价高：重复导入变两倍、脏行静默丢弃、
/// 未知分类写成悬空外键、金额解析错一位。一次列全偏差。
final class ImportCorpusTests: XCTestCase {

    private func csv(_ rows: [String]) -> String {
        ( ["id,type,amount,currency,occurred_at,merchant,category,note,source,financial_status,workflow_status"] + rows )
            .joined(separator: "\n")
    }

    private let goodRow = "11111111-1111-4111-8111-111111111111,expense,35.00,CNY,2026-10-01T04:00:00Z,星巴克,餐饮,拿铁,manual,active,confirmed"

    /// 逐行报告：不能"整体成功但少了几笔"，也不能"整体失败但没说是哪一行"。
    func testPreviewReportsRowLevelOutcome() {
        let preview = CSVImporter.preview(csv([
            goodRow,
            "",                                                        // 空行：忽略
            "bad,row",                                                 // 列数不对 → 报错
            "22222222-2222-4222-8222-222222222222,expense,notanumber,CNY,2026-10-02T04:00:00Z,商户,餐饮,,manual,active,confirmed",
            "33333333-3333-4333-8333-333333333333,expense,35.00,CNY,notadate,商户,餐饮,,manual,active,confirmed",
        ]))
        XCTAssertEqual(preview.valid.count, 1, "只有第一行是合法的")
        XCTAssertEqual(preview.errors.count, 3, "其余三行都要报出来（哪一行、为什么）")
        XCTAssertTrue(preview.errors.allSatisfy { !$0.reason.isEmpty })
    }

    /// 金额：两位小数、千分位、正负号、零、荒谬大数都要么正确解析要么明确报错。
    func testAmountParsingCorpus() {
        let cases: [(amount: String, expected: Int64?)] = [
            ("35", 3_500),
            ("35.00", 3_500),
            ("35.5", 3_550),
            ("35.55", 3_555),
            ("0", nil),
            ("-35", nil),
            ("", nil),
            ("abc", nil),
            ("999999999999999999999", nil),
        ]
        for item in cases {
            let row = "44444444-4444-4444-8444-444444444444,expense,\(item.amount),CNY,2026-10-01T04:00:00Z,商户,餐饮,,manual,active,confirmed"
            let preview = CSVImporter.preview(csv([row]))
            if let expected = item.expected {
                XCTAssertEqual(preview.valid.first?.amountMinor, expected,
                               "「\(item.amount)」应解析为 \(expected)")
            } else {
                XCTAssertTrue(preview.valid.isEmpty, "「\(item.amount)」不该被接受")
                XCTAssertEqual(preview.errors.count, 1)
            }
        }
    }

    /// 银行/支付宝导出的金额常带千分位，且会被正确引号包裹（`"1,234.56"`）。
    /// 未加引号的 `1,234.56` 在 CSV 里本来就是两列——拒绝它是**对的**，
    /// 所以分开验：带引号必须能解析，不带引号必须明确报错。
    func testQuotedThousandsSeparatorParses() {
        let quoted = "77777777-7777-4777-8777-777777777777,expense,\"1,234.56\",CNY,2026-10-01T04:00:00Z,商户,餐饮,,manual,active,confirmed"
        let preview = CSVImporter.preview(csv([quoted]))
        XCTAssertEqual(preview.valid.first?.amountMinor, 123_456,
                       "带引号的千分位金额要能解析（银行导出常见）：\(preview.errors.map { $0.reason })")

        let unquoted = "88888888-8888-4888-8888-888888888888,expense,1,234.56,CNY,2026-10-01T04:00:00Z,商户,餐饮,,manual,active,confirmed"
        let bad = CSVImporter.preview(csv([unquoted]))
        XCTAssertTrue(bad.valid.isEmpty, "未加引号的逗号会让列错位，必须拒绝")
        XCTAssertEqual(bad.errors.count, 1)
    }

    /// 同一份文件里同 id 出现两次：**不能变成两笔**。
    func testDuplicateIdsInOneFileDoNotBecomeTwoTransactions() async throws {
        let preview = CSVImporter.preview(csv([goodRow, goodRow]))
        // 解析阶段允许两行都在（预览要如实展示文件内容），去重发生在落库阶段：
        // 导入的幂等键由行 id 派生，写第二次会命中幂等。
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let result = try await CSVImporter.confirm(rows: preview.valid, ledger: store, merchants: store, categories: store)
        XCTAssertEqual(result.imported, 1, "同 id 只应落一笔")
        XCTAssertGreaterThanOrEqual(result.duplicatesSkipped, 1, "要如实报告去重了几行")
    }

    /// 缺列要明确说缺哪一列（而不是"格式错误"）。
    func testMissingRequiredColumnNamesTheColumn() {
        let withoutStatus = """
        id,type,amount,currency,occurred_at,merchant,category
        11111111-1111-4111-8111-111111111111,expense,35.00,CNY,2026-10-01T04:00:00Z,星巴克,餐饮
        """
        let preview = CSVImporter.preview(withoutStatus)
        XCTAssertTrue(preview.valid.isEmpty)
        XCTAssertTrue(preview.errors.contains { $0.reason.contains("financial_status") },
                      "要说出缺哪一列：\(preview.errors.map { $0.reason })")
    }

    /// 表头大小写/空格不敏感（用户从 Excel 导出的表头常带空格）。
    func testHeaderIsCaseAndSpaceInsensitive() {
        let messy = """
        ID, Type ,AMOUNT,Currency,Occurred_At,Financial_Status
        11111111-1111-4111-8111-111111111111,expense,35.00,CNY,2026-10-01T04:00:00Z,active
        """
        let preview = CSVImporter.preview(messy)
        XCTAssertEqual(preview.valid.count, 1, "表头大小写/空格不该影响导入")
    }

    /// 被冲销/删除的行不该进账（否则重复导入会把已更正的记录又变成有效记录）。
    func testInactiveRowsAreSkippedNotInserted() {
        let deleted = "55555555-5555-4555-8555-555555555555,expense,35.00,CNY,2026-10-01T04:00:00Z,商户,餐饮,,manual,deleted,confirmed"
        let preview = CSVImporter.preview(csv([goodRow, deleted]))
        XCTAssertEqual(preview.valid.count, 1)
        XCTAssertGreaterThanOrEqual(preview.skippedInactive, 1, "要报告跳过了几条已更正记录")
    }

    /// 未知分类名：导入**会**按名字建分类（与"备份恢复"同一策略——名字是跨文件/跨设备的键，
    /// 建了才能保住分类归属），但**必须如实报告建了几个**，否则用户的分类表会被悄悄灌入名字。
    func testUnknownCategoryIsCreatedButReported() async throws {
        let row = "66666666-6666-4666-8666-666666666666,expense,35.00,CNY,2026-10-01T04:00:00Z,商户,不存在的分类,,manual,active,confirmed"
        let preview = CSVImporter.preview(csv([row]))
        XCTAssertEqual(preview.valid.count, 1, "行本身合法，应当可以导入")

        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let before = try await store.fetchCategories().count
        let result = try await CSVImporter.confirm(rows: preview.valid, ledger: store, merchants: store, categories: store)
        let after = try await store.fetchCategories()
        XCTAssertEqual(after.count, before + 1, "未知分类名会按名字建出来（保住分类归属）")
        XCTAssertNotNil(after.first { $0.name == "不存在的分类" })
        XCTAssertEqual(result.categoriesCreated, 1, "建了几个分类必须如实报告")
    }
}
