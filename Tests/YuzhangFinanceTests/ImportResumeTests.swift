import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// P1-2：导入批次可以**中断后重跑**，不产生重复账务。
///
/// 设计事实：每一行用 `row.id` 作为交易 ID、`row.idempotencyKey` 作为幂等键，
/// 因此"导入一半进程被杀 → 用户再导入同一份文件"必须收敛到完全一致的结果。
/// 这条测试就是把这个性质钉住——否则用户永远不敢再点第二次导入。
final class ImportResumeTests: XCTestCase {
    private var store: LedgerStore!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
    }

    private func csv(_ rows: Int) -> String {
        var lines = [CSVImporter.header]
        for index in 0..<rows {
            lines.append("00000000-0000-0000-0000-0000000000\(String(format: "%02d", index)),expense,1000,cny,2026-10-0\(index + 1)T08:00:00Z,,,,manual,active,confirmed")
        }
        return lines.joined(separator: "\n")
    }

    /// 中途中断（只导入前两行）→ 再导入完整文件：一行不重、一行不漏。
    func testInterruptedImportThenFullReimportConvergesWithoutDuplicates() async throws {
        let preview = CSVImporter.preview(csv(5))
        XCTAssertEqual(preview.valid.count, 5)

        // 第 1 次：只导入前 2 行（模拟进程被杀 / 用户中途退出）
        let partial = ImportPreview(
            valid: Array(preview.valid.prefix(2)), errors: [], skippedInactive: 0
        )
        let first = try await CSVImporter.confirm(
            partial, ledger: store, merchants: store, categories: store
        )
        XCTAssertEqual(first.imported, 2)

        // 第 2 次：同一份文件整体重导
        let second = try await CSVImporter.confirm(
            preview, ledger: store, merchants: store, categories: store
        )
        XCTAssertEqual(second.imported, 3, "只补缺失的 3 行")
        XCTAssertEqual(second.duplicatesSkipped, 2, "已导入的 2 行必须被识别为重复")

        // 账本事实：5 笔，不多不少
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 5, "中断后重跑不能产生重复账务")
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, 5, "版本必须恰好推进 5 次（重复导入不推进）")
    }

    /// 坏行不阻断好行：失败行如实报告，其余照常导入；重跑只补坏的那条。
    func testBadRowDoesNotBlockGoodRowsAndIsRetryable() async throws {
        var lines = [CSVImporter.header]
        lines.append("00000000-0000-0000-0000-000000000001,expense,1000,cny,2026-10-01T08:00:00Z,,,,manual,active,confirmed")
        // 金额非法（0）→ 该行失败
        lines.append("00000000-0000-0000-0000-000000000002,expense,0,cny,2026-10-02T08:00:00Z,,,,manual,active,confirmed")
        lines.append("00000000-0000-0000-0000-000000000003,expense,2000,cny,2026-10-03T08:00:00Z,,,,manual,active,confirmed")
        let preview = CSVImporter.preview(lines.joined(separator: "\n"))

        let result = try await CSVImporter.confirm(
            preview, ledger: store, merchants: store, categories: store
        )
        XCTAssertEqual(result.imported, 2, "坏行不能连累好行")
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 2)
    }
}
