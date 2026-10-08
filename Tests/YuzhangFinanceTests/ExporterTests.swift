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
        XCTAssertEqual(backup.schemaVersion, 1)
        XCTAssertEqual(backup.accounts.count, 1)
        XCTAssertEqual(backup.transactions.first?.id, tx.id)
        XCTAssertEqual(backup.transactions.first?.amount.minorUnits, 2_500)
        XCTAssertEqual(backup.events.first?.effects.first?.direction, .decrease)
    }
}
