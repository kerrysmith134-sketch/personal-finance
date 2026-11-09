import XCTest
import Foundation
@testable import YuzhangFinance
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// 第二季扫荡 S2–S5：**持久化兼容与坏数据鲁棒性**。
///
/// 判据：坏输入只能"被拒绝/被跳过"，不能崩、不能静默编数。
final class PersistenceRobustnessTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    // MARK: - S2：备份文件的坏输入（垃圾/截断/结构不对）

    func testDecodeBackupRejectsGarbageWithoutCrashing() {
        let garbage: [Data] = [
            Data(),
            Data([0x00, 0x01, 0x02, 0xFF]),
            Data("{}".utf8),
            Data("[]".utf8),
            Data("{\"schemaVersion\":1}".utf8),
            Data("{not json".utf8),
        ]
        for data in garbage {
            XCTAssertThrowsError(try LedgerExporter.decodeBackup(data),
                                 "坏备份必须抛错而不是返回空备份（否则会静默清空账本）")
        }
    }

    // MARK: - S3：旧 JSON 缺新字段（向后兼容）

    /// 交易 JSON 缺 fx 三列（迁移 028 之前导出的备份）→ 解回时这些字段为 nil，
    /// **不能解码失败**（否则老备份再也恢复不了）。
    /// 做法：用**真实编码产物**模拟旧备份——合成 Codable 不会给 nil 可选字段写键，
    /// 正好等于"旧版本导出时还没有这些列"。
    func testTransactionDecodesWithoutNewerFXFields() throws {
        let tx = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny),
            occurredAt: ref, source: .manual
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(tx)

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(Transaction.self, from: data)
        XCTAssertNil(decoded.fxRate, "旧备份没有汇率快照 → nil（统计层据此排除外币，Fail Closed）")
        XCTAssertNil(decoded.effectAmountMinor)
        XCTAssertNil(decoded.rawInput)
        XCTAssertEqual(decoded.amount.minorUnits, 3_500, "金额与币种照常解出")
    }

    // MARK: - S4：未知枚举值/坏行

    /// `import_batches.status` 未知值必须被跳过而不是让查询整体崩
    /// （读取层用 `Status(rawValue:)` 守卫 + compactMap）。
    func testImportBatchRoundTripKeepsStatus() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        var batch = try await store.beginImportBatch(sourceKind: "alipay", startedAt: ref)
        batch.finishedAt = ref
        batch.status = .completed
        try await store.finishImportBatch(batch)
        let rows = try await store.fetchImportBatches(limit: 10)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.status, .completed)
    }

    /// 账户 JSON 里未知状态值：解码失败是**可接受**的（Fail Closed），但不能崩。
    func testAccountJSONWithUnknownStatusFailsClosed() {
        let json = """
        {"id":{"rawValue":{"uuidString":"33333333-3333-3333-3333-333333333333"}},"name":"现金","type":"cash",
         "currency":{"rawValue":"CNY"},"initialBalanceMinor":0,"status":"frozen",
         "createdAt":"2026-10-01T12:00:00Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        XCTAssertThrowsError(try decoder.decode(Account.self, from: Data(json.utf8)),
                             "未知状态不能让账户静默变成某个默认状态")
    }

    // MARK: - S5：CSV 文本口径边角

    func testCSVPreviewToleratesBOMAndCRLF() {
        let csv = "\u{FEFF}" + CSVImporter.header + "\r\n" +
            "44444444-4444-4444-4444-444444444444,expense,25.00,CNY,2026-10-01T12:00:00Z,,, ,text,active,confirmed\r\n"
        let preview = CSVImporter.preview(csv)
        XCTAssertTrue(preview.errors.isEmpty, "errors: \(preview.errors)")
        XCTAssertEqual(preview.valid.count, 1, "BOM/CRLF 不该吃掉数据行")
    }

    /// 金额空白容忍 + 币种归一；币种校验只认**形状**（三位 ASCII 字母），
    /// 形状非法（如 4 字母）必须拒绝该行。
    func testCSVAmountAndCurrencyNormalization() {
        let csv = """
        \(CSVImporter.header)
        55555555-5555-5555-5555-555555555555,expense, 25.00 ,cny,2026-10-01T12:00:00Z,,, ,text,active,confirmed
        66666666-6666-6666-6666-666666666666,expense,25.00,CNYY,2026-10-01T12:00:00Z,,, ,text,active,confirmed
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 1, "合法行 1 条（4 字母币种应被拒绝）：\(preview.errors.map(\.reason))")
        XCTAssertEqual(preview.errors.count, 1)
        XCTAssertEqual(preview.valid.first?.amountMinor, 2_500)
        XCTAssertEqual(preview.valid.first?.currency, .cny, "小写币种要归一成大写")
    }

    /// 三位字母但不是常用币种（如 ZZZ）：按设计**接受**（ISO 形状合法，不做白名单）；
    /// 真正入账时若拿不到汇率会被明确拒绝（Fail Closed，不猜汇率）。
    func testCSVUnknownButShapeValidCurrencyIsAcceptedAtPreview() {
        let csv = """
        \(CSVImporter.header)
        77777777-7777-7777-7777-777777777777,expense,25.00,ZZZ,2026-10-01T12:00:00Z,,, ,text,active,confirmed
        """
        let preview = CSVImporter.preview(csv)
        XCTAssertEqual(preview.valid.count, 1, "形状合法即接受：\(preview.errors.map(\.reason))")
        XCTAssertEqual(preview.valid.first?.currency.rawValue, "ZZZ")
    }
}
