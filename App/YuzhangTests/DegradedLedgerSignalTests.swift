import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
@testable import YuzhangProduct
@testable import yuzhang

/// 账本不完整时，界面必须**如实说"统计可能偏低"**。
///
/// 修前：启动自检发现的问题只存在 `integrityIssueSummary` 里，从未显示给用户
/// ——于是坏行被隔离后，预算/预测/画像照旧显示**偏低**的数字，看起来像真值。
final class DegradedLedgerSignalTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-degraded-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testCleanLedgerDoesNotShowDegradedBanner() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        await model.refresh()
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("degraded-1"), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .manual
        ))
        await model.refresh()

        XCTAssertEqual(model.refreshState, .ready)
        XCTAssertFalse(model.ledgerDataIsIncomplete, "干净账本不该显示数据不完整的提示")
        XCTAssertFalse(model.integrityHasIssues, "干净账本的自检不该报问题")
        XCTAssertEqual(model.integrityStatusText, "未发现问题")
    }

    /// 冷启动瞬间（还没刷新成功）不能误报"数据不完整"。
    @MainActor
    func testBeforeRefreshDoesNotReportIncomplete() async throws {
        let model = AppModel()
        await model.bootstrap()
        XCTAssertFalse(model.ledgerDataIsIncomplete, "未完成刷新前不该误报")
    }

    /// 故障注入：一笔**未知交易类型**的坏行被隔离后，
    /// 刷新成功、但已验证视图建不出来 → 信号必须为真。
    @MainActor
    func testQuarantinedTransactionRowFlipsTheSignal() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        await model.refresh()
        let accounts = try await store.fetchAccounts()
        let account = try XCTUnwrap(accounts.first)
        XCTAssertFalse(model.ledgerDataIsIncomplete, "先确认是干净的")

        // 直接插一笔 type 非法的交易。
        // 迁移 019 去掉了 `type` 的 CHECK（为 adjustment），所以坏行能进库，
        // 靠 `fetchTransactions` 读取时隔离并计入 `unknownTransactionTypes`。
        let badID = UUID().uuidString
        try await store.executeForTesting(
            """
            INSERT INTO transactions
              (id, account_id, type, amount_minor, currency_code,
               occurred_at, source, created_at, updated_at)
            VALUES (?, ?, 'mystery_type', 999999, 'CNY',
                    '2026-10-01T00:00:00Z', 'manual', '2026-10-01T00:00:00Z', '2026-10-01T00:00:00Z')
            """,
            [.text(badID), .text(account.id.rawValue.uuidString)]
        )

        await model.refresh()

        XCTAssertEqual(model.refreshState, .ready, "隔离坏行后刷新仍应成功（不是读取失败）")
        XCTAssertTrue(
            model.ledgerDataIsIncomplete,
            "坏行被隔离后必须如实说统计可能偏低，而不是继续显示偏低的数字当真值"
        )
        // 设置页「账本自检」行要说**具体几条**被隔离（此前是算了从不显示的死状态）
        XCTAssertTrue(model.integrityHasIssues, "自检行必须报告有问题")
        XCTAssertTrue(
            model.integrityStatusText.contains("1 条"),
            "自检要给出具体条数，而不是笼统一句有问题：\(model.integrityStatusText)"
        )
    }
}
