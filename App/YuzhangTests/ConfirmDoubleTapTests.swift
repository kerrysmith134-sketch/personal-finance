import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
import YuzhangProduct
@testable import yuzhang

/// 确认入口的**防双击**。
///
/// 缺陷：三个确认入口（逐笔/全部/会话）都没有"进行中"防护。
/// 账本写入有内容幂等键挡着双击，但**旁路动作没有**——
/// `establishRecurringPlanIfNeeded` 建的计划 id 是每次新 UUID、按 id upsert，
/// 双击就会建出两个重复计划。
final class ConfirmDoubleTapTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-doubletap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testConcurrentConfirmCreatesOneTransactionAndOnePlan() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        let categories = try await store.fetchCategories()
        let rent = try XCTUnwrap(categories.first { $0.name == "房租" } ?? categories.first)

        // 注入一条会触发"显式重复"的草稿（「每个月15号」= 明确说了重复）
        let raw = "每个月15号还房租 3000"
        // confirm 用的是 resolvedAmount（管线里 guard let amount = draft.resolvedAmount）
        let draft = TransactionDraft(
            extraction: TransactionExtraction(),
            resolvedAmount: Money(unchecked: 300_000, currency: .cny),
            resolvedDate: Date(),
            resolvedAccountID: account.id,
            resolvedCategoryID: rent.id,
            type: .expense
        )
        let entry = RecordFlow.PendingDraft(id: UUID(), draft: draft, raw: raw, source: .text)
        model.pendingDrafts = [entry]

        // 双击：两个并发调用打同一个 id
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await model.confirmPendingDraft(entry.id) }
            group.addTask { await model.confirmPendingDraft(entry.id) }
            await group.waitForAll()
        }

        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "双击只能记一笔，实际 \(transactions.count) 笔")

        let plans = try await store.fetchRecurringPlans()
        XCTAssertEqual(plans.count, 1, "双击只能建一个重复计划，实际 \(plans.count) 个")
    }
}
