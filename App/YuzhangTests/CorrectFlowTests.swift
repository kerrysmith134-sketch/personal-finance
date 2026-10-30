import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
@testable import yuzhang

/// **记错账的补救流程**（App 层接线）：记一笔 → 删除/冲销 → 从统计里消失、但仍可回溯。
///
/// Data 层已有 `CorrectionSideEffectTests`（冲销后不计入统计等）；
/// 这里补的是**App 接线**那一段：`AppModel.correct(...)` 是否真的写库、
/// 并把界面状态带回去（`detailTransaction` 清空、事件表强制重载、刷新）。
final class CorrectFlowTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-correct-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testDeleteThroughAppModelMarksAndExcludesFromTotals() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        let categories = try await store.fetchCategories()
        let expenseCategory = try XCTUnwrap(categories.first { $0.kind == .expense })

        // 记一笔
        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("correct-flow-1"), type: .expense,
            amount: Money(unchecked: 9_900, currency: .cny), accountID: account.id,
            occurredAt: Date(), categoryID: expenseCategory.id, source: .manual
        ))
        await model.refresh()
        XCTAssertTrue(model.transactions.contains { $0.id == tx.id }, "记完后界面上应有这笔")

        // 删除（"这笔没发生"）
        await model.correct(transactionID: tx.id, mode: .delete, reason: "记错了")

        // 界面上不应再有这笔可用交易
        XCTAssertFalse(
            model.transactions.contains { $0.id == tx.id && $0.financialStatus == .active },
            "删除后这笔仍以 active 状态出现在界面上"
        )
        // 但记录本身仍在库中（可回溯），只是标记为删除
        let stored = try await store.fetchTransactions()
        let original = try XCTUnwrap(stored.first { $0.id == tx.id })
        XCTAssertEqual(original.financialStatus, .deleted, "库里应保留记录并标记为已删除（不静默抹掉）")
    }

    /// 冲销（"发生了但有更正"）同样要生效，且与删除区分
    @MainActor
    func testReverseThroughAppModelMarksAsReversed() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)

        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("correct-flow-2"), type: .expense,
            amount: Money(unchecked: 5_000, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .manual
        ))
        await model.refresh()

        await model.correct(transactionID: tx.id, mode: .reverse, reason: "多记了一次")

        let stored = try await store.fetchTransactions()
        let original = try XCTUnwrap(stored.first { $0.id == tx.id })
        XCTAssertEqual(original.financialStatus, .reversed, "冲销应标记为 reversed 而不是 deleted")
        XCTAssertFalse(model.transactions.contains { $0.id == tx.id && $0.financialStatus == .active })
    }
}
