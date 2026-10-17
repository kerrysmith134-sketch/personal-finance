import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData
@testable import YuzhangProduct

/// **对抗性 TDD · 第 9 轮**：备份/恢复是否保住**新加的字段**。
///
/// 报销状态、归属标签、分类拆分都是后来加在交易上的。
/// 如果备份漏了它们，用户换机后账目"看起来完好"、**只有细节悄悄没了**——
/// 而那是上架后最严重的一类数据事故（无法追溯、无法补救）。
final class BackupNewFieldFidelityTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeStore() async throws -> LedgerStore {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        return store
    }

    private func exportData(_ store: LedgerStore) async throws -> Data {
        let accounts = try await store.fetchAccounts()
        let transactions = try await store.fetchTransactions()
        let events = (try? await store.fetchEvents()) ?? []
        let categories = try await store.fetchCategories()
        let personalization = try? await store.personalizationPayload()
        return try LedgerExporter.jsonBackup(
            accounts: accounts, transactions: transactions, events: events,
            exportedAt: base,
            categoryNames: Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) }),
            personalization: personalization
        )
    }

    /// 报销状态 + 归属标签 + 分类拆分，经过"导出 → 恢复"都要还在。
    func testNewFieldsSurviveBackupRoundTrip() async throws {
        let source = try await makeStore()
        let account = try await source.fetchAccounts()[0]
        let categories = try await source.fetchCategories()
        guard let dining = categories.first(where: { $0.name == "餐饮" }),
              let shopping = categories.first(where: { $0.name == "购物" }),
              let daily = categories.first(where: { $0.name == "日用" }) else {
            return XCTFail("缺少预置分类")
        }
        let son = try await source.ensureBeneficiaryTag(named: "儿子")

        // 一笔待报销 + 归属
        let monitor = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("bk-1"), type: .expense,
            amount: Money(unchecked: 149_800, currency: .cny), accountID: account.id,
            occurredAt: base, categoryID: shopping.id, source: .manual
        ))
        try await source.setReimbursement(transactionID: monitor.id, status: .pending)
        try await source.setBeneficiary(transactionID: monitor.id, tagID: son.id)

        // 一笔带拆分的
        let grocery = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("bk-2"), type: .expense,
            amount: Money(unchecked: 12_860, currency: .cny), accountID: account.id,
            occurredAt: base.addingTimeInterval(60), categoryID: daily.id, source: .manual
        ))
        try await source.saveCategorySplits(transactionID: grocery.id, splits: [
            CategorySplit(categoryID: dining.id, amountMinor: 8_000, itemNames: ["炒锅"]),
            CategorySplit(categoryID: shopping.id, amountMinor: 4_860, itemNames: ["薯片"]),
        ])

        let data = try await exportData(source)

        // 恢复到全新空库
        let target = try LedgerStore(inMemory: true)
        let decoded = try LedgerExporter.decodeBackup(data)
        _ = try await target.restoreBackup(
            accounts: decoded.accounts, transactions: decoded.transactions, events: decoded.events,
            categoryNames: decoded.categoryNames ?? [:], merchantNames: decoded.merchantNames ?? [:],
            personalization: decoded.personalization
        )

        let restored = try await target.fetchTransactions()
        let restoredMonitor = restored.first { $0.amount.minorUnits == 149_800 }
        XCTAssertEqual(restoredMonitor?.reimbursement, .pending, "报销状态必须恢复")
        XCTAssertNotNil(restoredMonitor?.beneficiaryTagID, "归属标签必须恢复")
        let tags = try await target.fetchBeneficiaryTags()
        XCTAssertEqual(restoredMonitor?.beneficiaryTagID.map { tag in tags.first { $0.id == tag }?.name } ?? nil,
                       "儿子", "归属要重新连到同名标签")

        let restoredGrocery = restored.first { $0.amount.minorUnits == 12_860 }
        guard let groceryID = restoredGrocery?.id else { return XCTFail("拆分那笔没恢复") }
        let splits = try await target.fetchCategorySplits(transactionID: groceryID)
        XCTAssertEqual(splits.count, 2, "分类拆分必须恢复")
        XCTAssertEqual(splits.reduce(Int64(0)) { $0 + $1.amountMinor }, 12_860,
                       "拆分合计必须等于金额")
    }

    /// 恢复后再导出 → 内容一致（幂等；否则反复备份会漂移）。
    func testBackupRestoreIsStableAcrossTwoRounds() async throws {
        let source = try await makeStore()
        let account = try await source.fetchAccounts()[0]
        _ = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("r-1"), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny), accountID: account.id,
            occurredAt: base, source: .manual
        ))
        let first = try await exportData(source)
        let target = try LedgerStore(inMemory: true)
        let decoded = try LedgerExporter.decodeBackup(first)
        _ = try await target.restoreBackup(
            accounts: decoded.accounts, transactions: decoded.transactions, events: decoded.events,
            categoryNames: decoded.categoryNames ?? [:], merchantNames: decoded.merchantNames ?? [:],
            personalization: decoded.personalization
        )
        let second = try await exportData(target)
        let a = try LedgerExporter.decodeBackup(first)
        let b = try LedgerExporter.decodeBackup(second)
        XCTAssertEqual(a.transactions.count, b.transactions.count, "两轮后账目数量应一致")
        XCTAssertEqual(a.transactions.reduce(Int64(0)) { $0 + $1.amount.minorUnits },
                       b.transactions.reduce(Int64(0)) { $0 + $1.amount.minorUnits },
                       "两轮后金额合计应一致")
    }

    /// 重复恢复同一份备份 → 不产生重复账目（幂等键保护）。
    func testRestoringSameBackupTwiceIsIdempotent() async throws {
        let source = try await makeStore()
        let account = try await source.fetchAccounts()[0]
        _ = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("dup-1"), type: .expense,
            amount: Money(unchecked: 5_000, currency: .cny), accountID: account.id,
            occurredAt: base, source: .manual
        ))
        let data = try await exportData(source)
        let target = try LedgerStore(inMemory: true)
        for _ in 0..<2 {
            let decoded = try LedgerExporter.decodeBackup(data)
            _ = try await target.restoreBackup(
                accounts: decoded.accounts, transactions: decoded.transactions, events: decoded.events,
                categoryNames: decoded.categoryNames ?? [:], merchantNames: decoded.merchantNames ?? [:],
                personalization: decoded.personalization
            )
        }
        let restored = try await target.fetchTransactions()
        XCTAssertEqual(restored.count, 1, "重复恢复不该翻倍")
    }
}
