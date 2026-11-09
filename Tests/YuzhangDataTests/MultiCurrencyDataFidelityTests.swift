import XCTest
import Foundation
import YuzhangFinance
import YuzhangShared
import YuzhangDomain
@testable import YuzhangData

/// 轮 5–6：**多币种数据在"备份/导入"两条进出路径上的保真**。
///
/// 迁移 028 给 transactions 加了 fx_rate/effect_amount/effect_currency 三列，
/// 统计层靠它们把外币消费折算进报表。任何一条进出路径漏掉这三列，
/// 恢复/迁移后外币消费就会**从统计里静默消失**（或退回按分当元的错值）。
final class MultiCurrencyDataFidelityTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        return (store, account.id)
    }

    private func recordJPY(
        _ store: LedgerStore, account: AccountID, rawInput: String?, receipt: String?
    ) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString),
            type: .expense,
            amount: Money(unchecked: 12_000, currency: .jpy),
            effectAmount: Money(unchecked: 60_000, currency: .cny),
            fxRate: Decimal(string: "0.05"),
            accountID: account, occurredAt: ref,
            rawInput: rawInput, receiptPath: receipt, source: .text
        ))
    }

    // MARK: - 轮 5：备份导出/恢复保留 FX 快照与 U5 校正

    func testBackupRestorePreservesFXSnapshotAndCorrection() async throws {
        let (source, account) = try await makeStore()
        let original = try await recordJPY(
            source, account: account,
            rawInput: "在日本买了个包 12000 日元", receipt: "receipts/jp1.jpg"
        )
        // U5：银行实际入账 630.00 CNY（含 5% 货转费）→ 校正
        try await source.correctEffectAmount(transactionID: original.id, correctedMinor: 63_000)

        let data = try LedgerExporter.jsonBackup(
            accounts: try await source.fetchAccounts(),
            transactions: try await source.fetchTransactions(),
            events: try await source.fetchEvents(),
            exportedAt: ref
        )
        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        let backup = try LedgerExporter.decodeBackup(data)
        _ = try await target.restoreBackup(
            accounts: backup.accounts, transactions: backup.transactions, events: backup.events
        )

        let restoredRows = try await target.fetchTransactions()
        let restored = try XCTUnwrap(restoredRows.first)
        XCTAssertEqual(restored.amount.minorUnits, 12_000, "原币金额")
        XCTAssertEqual(restored.amount.currency, .jpy, "原币币种")
        XCTAssertEqual(restored.fxRate, Decimal(string: "0.05"), "汇率快照必须随备份走")
        XCTAssertEqual(restored.effectAmountMinor, 60_000, "中间价折算值")
        XCTAssertEqual(restored.effectCurrency, .cny)
        XCTAssertEqual(restored.correctedEffectAmountMinor, 63_000,
                       "U5 校正（银行实际入账）不能在换机后丢失")
        XCTAssertEqual(restored.rawInput, "在日本买了个包 12000 日元", "原始输入保真")
        XCTAssertEqual(restored.receiptPath, "receipts/jp1.jpg", "小票图保真")
    }

    // MARK: - 轮 6：CSV 导入的外币折算（端到端，验证小数位口径真的接上了）

    func testCSVImportConvertsForeignCurrencyWithCorrectScale() async throws {
        let csv = """
        \(CSVImporter.header)
        11111111-1111-1111-1111-111111111111,expense,12000,JPY,2026-10-01T12:00:00Z,,,"在日本买了个包",text,active,confirmed
        """
        let (store, _) = try await makeStore()
        let preview = CSVImporter.preview(csv)
        XCTAssertTrue(preview.errors.isEmpty, "errors: \(preview.errors)")
        let result = try await CSVImporter.confirm(
            preview, ledger: store, merchants: store, categories: store,
            fx: FixedRateFXProvider(["JPY-CNY": Decimal(string: "0.05")!])
        )
        XCTAssertTrue(result.failed.isEmpty, "failed: \(result.failed)")

        let importedRows = try await store.fetchTransactions()
        let imported = try XCTUnwrap(importedRows.first)
        XCTAssertEqual(imported.amount.minorUnits, 12_000, "12000 日元（0 位小数）")
        XCTAssertEqual(imported.amount.currency, .jpy)
        XCTAssertEqual(imported.effectAmountMinor, 60_000,
                       "12000 × 0.05 = ¥600.00 = 60000 minor（小数位口径：JPY 0 位 → CNY 2 位）")
        XCTAssertEqual(imported.effectCurrency, .cny)
        XCTAssertEqual(imported.fxRate, Decimal(string: "0.05"))
    }
}
