import XCTest
import YuzhangDomain
@testable import YuzhangProduct

/// 导入记录的用户可见呈现（「用户之后能查到上次导入进了多少」的兑现）。
///
/// 背景：`import_batches` 一直在写、`fetchImportBatches` 也有测试，
/// 但**没有任何界面读它**——承诺了"之后能查到"，实际查不到。
final class ImportHistoryPresentationTests: XCTestCase {
    private var shanghai: TimeZone { TimeZone(identifier: "Asia/Shanghai")! }
    private var date: Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghai
        return cal.date(from: DateComponents(year: 2026, month: 8, day: 3, hour: 12))!
    }

    private func batch(
        sourceKind: String = "alipay", imported: Int = 12, duplicatesSkipped: Int = 3,
        failedCount: Int = 0, status: ImportBatch.Status = .completed
    ) -> ImportBatch {
        ImportBatch(
            sourceKind: sourceKind, startedAt: date, finishedAt: date,
            totalRows: imported + duplicatesSkipped + failedCount,
            imported: imported, duplicatesSkipped: duplicatesSkipped,
            failedCount: failedCount, status: status
        )
    }

    /// 平台名：已知来源给人话，未知来源原样显示（**不编**）。
    func testPlatformLabels() {
        XCTAssertEqual(ImportHistoryPresentation.platformLabel("alipay"), "支付宝")
        XCTAssertEqual(ImportHistoryPresentation.platformLabel("wechat"), "微信")
        XCTAssertEqual(ImportHistoryPresentation.platformLabel("unknown"), "账单文件")
        XCTAssertEqual(ImportHistoryPresentation.platformLabel("csv"), "csv",
                       "未知来源原样显示，不猜")
    }

    /// 未收尾/整批失败要明说：running 是进程被杀留下的，
    /// 不说清用户不知道为什么"没导完"；failed 与"个别行失败"是两回事，措辞要能区分。
    func testStatusLabels() {
        XCTAssertEqual(ImportHistoryPresentation.statusLabel(.running), "未完成")
        XCTAssertEqual(ImportHistoryPresentation.statusLabel(.failed), "整批失败")
        XCTAssertNil(ImportHistoryPresentation.statusLabel(.completed), "正常完成不加噪音")
    }

    /// 一行摘要：日期 · 平台 · 结果计数（0 的分支不出现）。
    func testCompletedSummary() {
        XCTAssertEqual(
            ImportHistoryPresentation.summary(for: batch(), timeZone: shanghai),
            "8月3日 · 支付宝 · 导入 12 笔，跳过重复 3 笔"
        )
    }

    /// 全是 0 也要说人话（不能留一个空的计数位）。
    func testZeroCountsStillReadable() {
        XCTAssertEqual(
            ImportHistoryPresentation.summary(
                for: batch(imported: 0, duplicatesSkipped: 0, failedCount: 0), timeZone: shanghai
            ),
            "8月3日 · 支付宝 · 导入 0 笔"
        )
    }

    /// running → 末尾标"未完成"；failed → 标"整批失败"，
    /// 且"失败 N 笔"（个别行）与"整批失败"并存时措辞不混淆。
    func testAbnormalStatusAppended() {
        let running = ImportHistoryPresentation.summary(
            for: batch(imported: 2, duplicatesSkipped: 0, status: .running), timeZone: shanghai
        )
        XCTAssertTrue(running.hasSuffix("· 未完成"), running)

        let failed = ImportHistoryPresentation.summary(
            for: batch(imported: 3, duplicatesSkipped: 0, failedCount: 1, status: .failed),
            timeZone: shanghai
        )
        XCTAssertTrue(failed.contains("失败 1 笔"), failed)
        XCTAssertTrue(failed.hasSuffix("· 整批失败"), failed)
    }

    /// 只展示最近 N 条（我的页不铺满整页），顺序保持（store 已按时间倒序）。
    func testRecentKeepsOrderAndLimits() {
        let batches = (0..<7).map { _ in batch() }
        XCTAssertEqual(ImportHistoryPresentation.recent(batches, limit: 5).count, 5)
        XCTAssertEqual(ImportHistoryPresentation.recent(batches).count, 5, "默认 5 条")
        XCTAssertEqual(ImportHistoryPresentation.recent([], limit: 5).count, 0)
        XCTAssertEqual(ImportHistoryPresentation.recent(Array(batches.prefix(2)), limit: 5).count, 2)
    }
}
