import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
@testable import yuzhang

/// **V6 证据链的 UI 下钻**：明细页点分类 → 看到构成它的那几笔。
///
/// 引擎层已补（`ProactiveNudgeEngineTests` 的 evidence 两条）；
/// 这里补的是 **App 接线**：`loadEvidence(categoryName:)` 是否真的把
/// 该分类的交易装进 `evidenceTransactions`（sheet 才有东西可显示）。
final class CategoryEvidenceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-evidence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testLoadEvidenceFillsTransactionsForThatCategory() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        let categories = try await store.fetchCategories()
        let dining = try XCTUnwrap(categories.first { $0.name == "餐饮" })
        let transport = try XCTUnwrap(categories.first { $0.kind == .expense && $0.id != dining.id })

        // 餐饮 2 笔、交通 1 笔（证据必须只含餐饮的）
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("ev-1"), type: .expense,
            amount: Money(unchecked: 6_800, currency: .cny), accountID: account.id,
            occurredAt: Date(), categoryID: dining.id, source: .manual
        ))
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("ev-2"), type: .expense,
            amount: Money(unchecked: 12_000, currency: .cny), accountID: account.id,
            occurredAt: Date(), categoryID: dining.id, source: .manual
        ))
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("ev-3"), type: .expense,
            amount: Money(unchecked: 5_000, currency: .cny), accountID: account.id,
            occurredAt: Date(), categoryID: transport.id, source: .manual
        ))
        await model.refresh()

        // 点分类 → 装证据
        await model.loadEvidence(categoryName: "餐饮")

        XCTAssertEqual(model.evidenceTitle, "餐饮", "sheet 标题应是被点的分类")
        XCTAssertEqual(model.evidenceTransactions.count, 2,
                       "证据里应有 2 笔餐饮，实际 \(model.evidenceTransactions.count) 笔")
        let amounts = Set(model.evidenceTransactions.map { $0.amount.minorUnits })
        XCTAssertEqual(amounts, [6_800, 12_000], "证据混入了别的分类的金额：\(amounts)")

        // 换一个分类，证据要跟着换（不能残留上一次的）
        await model.loadEvidence(categoryName: transport.name)
        XCTAssertEqual(model.evidenceTransactions.count, 1, "换分类后证据没跟着换")
        XCTAssertEqual(model.evidenceTransactions.first?.amount.minorUnits, 5_000)
    }
}
