import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 导出（CSV/JSON Backup）+ 注入载荷在导出中的转义安全。
final class ExporterTests: XCTestCase {
    private let cny = CurrencyCode.cny

    func testCSVEscapingAndOrder() {
        let merchant = MerchantID()
        let category = CategoryID()
        let tx = Transaction(
            accountID: AccountID(),
            type: .expense,
            amount: Money(unchecked: 3_500, currency: cny),
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            merchantID: merchant,
            categoryID: category,
            note: "含逗号, 引号\" 和换行\nAA分摊",
            source: .text
        )
        let csv = LedgerExporter.csv(
            transactions: [tx],
            merchantNames: [merchant: " evil, star"],
            categoryNames: [category: "咖啡饮品"]
        )
        XCTAssertTrue(csv.hasPrefix("id,type,amount,currency,occurred_at"))
        XCTAssertTrue(csv.contains("\"含逗号, 引号\"\" 和换行\nAA分摊\""), "含逗号/引号/换行的字段必须加引号并双写引号")
        XCTAssertTrue(csv.contains("35.00"))
        XCTAssertTrue(csv.contains(" evil, star"))
        // 按时间排序输出
        let earlier = Transaction(accountID: AccountID(), type: .income, amount: Money(unchecked: 1, currency: cny), occurredAt: Date(timeIntervalSince1970: 1_759_000_000), source: .manual)
        let csv2 = LedgerExporter.csv(transactions: [tx, earlier])
        let lines = csv2.split(separator: "\n")
        XCTAssertTrue(lines[1].contains("income"), "更早的交易在前")
    }

    func testJSONBackupRoundtrip() throws {
        let account = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 1_000)
        let tx = Transaction(
            accountID: account.id,
            type: .expense,
            amount: Money(unchecked: 2_500, currency: cny),
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            note: "注释\"引号",
            source: .voice
        )
        let event = EconomicEvent(
            transactionID: tx.id,
            type: .expense,
            effects: [EconomicEffect(accountID: account.id, direction: .decrease, amount: tx.amount)],
            occurredAt: tx.occurredAt
        )
        let data = try LedgerExporter.jsonBackup(accounts: [account], transactions: [tx], events: [event], exportedAt: Date())
        let backup = try LedgerExporter.decodeBackup(data)
        // v2：备份额外携带"分类/商户 ID→名字"（换机后重连引用）；
        // v3：再加"导出时的账本版本"（事后能回答"这份备份是哪一版"，撕裂也能自查）。
        // v4：再加"个人化数据"（标签/学到的词/小票拆分）——不带它们换机即**静默丢失**。
        // 老文件仍可解码：新增字段全部是可选，由 OldBackupWithoutNewFieldsStillDecodes 守着。
        XCTAssertEqual(backup.schemaVersion, 4)
        XCTAssertEqual(backup.accounts.count, 1)
        XCTAssertEqual(backup.transactions.first?.id, tx.id)
        XCTAssertEqual(backup.transactions.first?.amount.minorUnits, 2_500)
        XCTAssertEqual(backup.events.first?.effects.first?.direction, .decrease)
    }

    /// 表头必须是**唯一一份**定义，且与每行字段数一致（列错位是导出的经典事故：
    /// 用户拿去表格打开，金额跑到备注列）。同时必须带齐"能追溯"的列。
    func testHeaderMatchesRowWidthAndCarriesTraceabilityColumns() {
        let tx = Transaction(
            accountID: AccountID(),
            type: .expense,
            amount: Money(unchecked: 1_234, currency: cny),
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            source: .manual
        )
        let csv = LedgerExporter.csv(transactions: [tx])
        let lines = csv.split(separator: "\n").map(String.init)
        let header = lines[0].split(separator: ",", omittingEmptySubsequences: false).count
        XCTAssertEqual(header, LedgerExporterCSVHeader.columns.count)
        XCTAssertEqual(lines[1].split(separator: ",", omittingEmptySubsequences: false).count, header,
                       "数据行列数与表头不一致，导出会错位")
        for column in LedgerExporterCSVHeader.columns {
            XCTAssertTrue(LedgerExporterCSVHeader.value.contains(column))
        }
        for column in ["account", "destination_account", "raw_input", "receipt_path"] {
            XCTAssertTrue(LedgerExporterCSVHeader.columns.contains(column), "缺少可追溯列 \(column)")
        }
    }
}
