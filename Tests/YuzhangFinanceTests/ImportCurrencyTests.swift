import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// C-35：导入金额必须按**币种最小单位**换算（日元没有小数位）。
/// C-34：同名但不同币种的账户不能被当成同一个。
final class ImportCurrencyTests: XCTestCase {
    private func csv(currency: String, amount: String, account: String? = nil) -> String {
        let accountColumn = account == nil ? "" : ",account"
        let accountValue = account == nil ? "" : ",\(account!)"
        return """
        \(CSVImporter.header)\(accountColumn)
        00000000-0000-0000-0000-000000000001,expense,\(amount),\(currency),2026-10-01T08:00:00Z,,,备注,manual,active,confirmed\(accountValue)
        """
    }

    func testJPYAmountIsNotMultipliedBy100() throws {
        let preview = CSVImporter.preview(csv(currency: "jpy", amount: "1000"))
        let row = try XCTUnwrap(preview.valid.first)
        XCTAssertEqual(row.amountMinor, 1_000, "日元 1000 元 = 1000 minor units（不是 100000）")
        XCTAssertEqual(row.currency, .jpy)
    }

    func testCNYAmountStillUsesCents() throws {
        let preview = CSVImporter.preview(csv(currency: "cny", amount: "12.34"))
        let row = try XCTUnwrap(preview.valid.first)
        XCTAssertEqual(row.amountMinor, 1_234, "人民币 12.34 元 = 1234 分")
    }

    /// 同名但不同币种：导入日元行时必须新建/选中日元账户，不能复用人民币账户。
    func testSameNameDifferentCurrencyDoesNotReuseAccount() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let cnyCash = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )

        let preview = CSVImporter.preview(csv(currency: "jpy", amount: "1000", account: "现金"))
        _ = try await CSVImporter.confirm(
            preview, ledger: store, merchants: store, categories: store
        )
        let accounts = try await store.fetchAccounts()
        let jpyAccounts = accounts.filter { $0.name == "现金" && $0.currency == .jpy }
        XCTAssertEqual(jpyAccounts.count, 1, "沪深人民币账户不能被日元行复用")
        XCTAssertEqual(accounts.filter { $0.name == "现金" }.count, 2, "同名不同币种应是两个账户")

        let transactions = try await store.fetchTransactions()
        let tx = try XCTUnwrap(transactions.first)
        XCTAssertEqual(tx.accountID, jpyAccounts[0].id, "这笔应落在日元账户里")
        XCTAssertNotEqual(tx.accountID, cnyCash.id)
    }
}
