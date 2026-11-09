import XCTest
import Foundation
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// 轮 27–30：呈现层的**边角与诚实性**（错误文案 / 导入记录 / 通知权限 / 证据链）。
final class PresentationEdgeTests: XCTestCase {
    private var shanghai: TimeZone { TimeZone(identifier: "Asia/Shanghai")! }
    private var day: Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = shanghai
        return cal.date(from: DateComponents(year: 2026, month: 8, day: 3, hour: 12))!
    }

    // MARK: - 轮 27：ErrorCopy 的嵌套/退化输入

    /// 嵌套：外层错误带中文描述时直接用；LocalizedError 但描述为 nil → 继续往下走。
    func testErrorCopyFallsBackWhenLocalizedErrorHasNoDescription() {
        struct NoDescription: LocalizedError { var errorDescription: String? { nil } }
        let text = ErrorCopy.message(for: NoDescription())
        XCTAssertFalse(text.isEmpty)
        XCTAssertTrue(text.contains(where: { $0.isCJK }), text)
        XCTAssertFalse(text.contains("NoDescription") || text.contains("couldn't be completed"), text)
    }

    /// 包装型错误（底层是 DecodingError）也要给出可行动的话，不能只回桥接串。
    func testErrorCopyOnWrappedSystemErrorIsHuman() {
        struct Wrapper: Error { let underlying: Error }
        let wrapped = Wrapper(underlying: DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "bad json")
        ))
        let text = ErrorCopy.message(for: wrapped)
        XCTAssertTrue(text.contains(where: { $0.isCJK }), text)
        XCTAssertFalse(text.contains("Wrapper"), text)
    }

    // MARK: - 轮 28：导入记录的退化输入

    /// 未知平台原样显示；未来时间也能格式化（时钟回拨不崩）；0 计数说人话。
    func testImportHistoryDegenerateInputs() {
        let future = day.addingTimeInterval(86_400 * 30)
        let batch = ImportBatch(
            sourceKind: "mystery-bank", startedAt: future, finishedAt: future,
            totalRows: 0, imported: 0, duplicatesSkipped: 0, failedCount: 0,
            status: .completed
        )
        let line = ImportHistoryPresentation.summary(for: batch, timeZone: shanghai)
        XCTAssertTrue(line.contains("mystery-bank"), "未知来源原样显示，不猜：\(line)")
        XCTAssertTrue(line.contains("导入 0 笔"), line)
        XCTAssertFalse(line.contains("nil"), line)
        XCTAssertFalse(line.contains("Optional"), line)
    }

    /// 全部分支都不出现的计数不打出来（避免"跳过重复 0 笔"这种噪音）。
    func testImportHistoryOmitsZeroBranches() {
        let batch = ImportBatch(
            sourceKind: "alipay", startedAt: day, finishedAt: day,
            totalRows: 5, imported: 5, status: .completed
        )
        let line = ImportHistoryPresentation.summary(for: batch, timeZone: shanghai)
        XCTAssertFalse(line.contains("跳过重复"), line)
        XCTAssertFalse(line.contains("失败"), line)
        XCTAssertEqual(line, "8月3日 · 支付宝 · 导入 5 笔")
    }

    // MARK: - 轮 29：通知权限错误必须可行动

    func testNotificationPermissionErrorIsActionable() {
        let text = NotificationPermissionError.denied.localizedDescription
        XCTAssertTrue(text.contains("权限"), text)
        XCTAssertTrue(text.contains("设置"), "要告诉用户去哪开：\(text)")
        XCTAssertFalse(text.contains("denied"), text)
    }

    /// 每周摘要的触发组件：稳定标识 + 每周重复（开启即替换、关闭能取消）。
    func testWeeklySummaryScheduleIsStableAndWeekly() {
        XCTAssertEqual(WeeklySummarySchedule.identifier, "yuzhang.weekly-summary")
        let components = WeeklySummarySchedule.triggerComponents(calendar: calendar())
        XCTAssertEqual(components.weekday, 1, "周日")
        XCTAssertEqual(components.hour, 20)
        // 用注入日历验证真的能落到下一个周日 20:00（不是永远不响）
        let next = calendar().nextDate(after: day, matching: components, matchingPolicy: .nextTime)
        XCTAssertNotNil(next)
        XCTAssertEqual(calendar().component(.weekday, from: next!), 1)
        XCTAssertEqual(calendar().component(.hour, from: next!), 20)
    }

    private func calendar() -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = shanghai
        return c
    }

    // MARK: - 轮 30：证据链解析的退化输入

    /// 只有**用户自己的分类**才给箭头；标签行（区间/分类/口径）不给假箭头。
    func testEvidenceLinkOnlyLinksRealCategories() {
        let known: Set<String> = ["餐饮", "交通"]
        XCTAssertEqual(AskEvidenceLink.resolve("餐饮：+¥120，贡献 30%", knownCategories: known),
                       .category("餐饮"))
        XCTAssertEqual(AskEvidenceLink.resolve("交通：-¥30", knownCategories: known),
                       .category("交通"))
        XCTAssertEqual(AskEvidenceLink.resolve("区间：2026-10-01 起", knownCategories: known), .none)
        XCTAssertEqual(AskEvidenceLink.resolve("口径：本月 1 日至今", knownCategories: known), .none)
        XCTAssertEqual(AskEvidenceLink.resolve("没有任何分隔符", knownCategories: known), .none)
        XCTAssertEqual(AskEvidenceLink.resolve("", knownCategories: known), .none)
    }

    /// `分类：餐饮 8 笔` 形态要能取出值里的分类名；未知分类不得误连。
    func testEvidenceLinkHandlesLabelFormAndUnknownCategory() {
        let known: Set<String> = ["餐饮"]
        XCTAssertEqual(AskEvidenceLink.resolve("分类：餐饮 8 笔", knownCategories: known), .category("餐饮"))
        XCTAssertEqual(AskEvidenceLink.resolve("分类：不存在 8 笔", knownCategories: known), .none)
        // 半角冒号也要认（模型/引擎拼串风格不统一）
        XCTAssertEqual(AskEvidenceLink.resolve("餐饮: +¥120", knownCategories: known), .category("餐饮"))
    }
}

private extension Character {
    var isCJK: Bool { isASCII == false && isLetter }
}
