import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangProduct

/// 第三季 R26–R30：**产品层时间/文件/降级口径**。
final class ProductScheduleNamingTests: XCTestCase {
    private var shanghai: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int) -> Date {
        shanghai.date(from: DateComponents(year: y, month: m, day: d, hour: h, minute: min))!
    }

    // MARK: - R26：每日简报时点（9:00）

    func testDailyBriefNextFireDateBeforeAndAfterNine() {
        let morning = date(2026, 10, 20, 8, 0)
        let target = DailyBriefSchedule.nextFireDate(from: morning, calendar: shanghai)
        XCTAssertEqual(shanghai.component(.day, from: target), 20, "9:00 之前 → 今天 9:00")
        XCTAssertEqual(shanghai.component(.hour, from: target), 9)
        XCTAssertEqual(shanghai.component(.minute, from: target), 0)

        let evening = date(2026, 10, 20, 22, 0)
        let tomorrow = DailyBriefSchedule.nextFireDate(from: evening, calendar: shanghai)
        XCTAssertEqual(shanghai.component(.day, from: tomorrow), 21, "9:00 之后 → 明天 9:00")
        XCTAssertEqual(shanghai.component(.hour, from: tomorrow), 9)
    }

    /// 跨月/跨年：12 月 31 日晚上 → 次年 1 月 1 日 9:00（不能算出 13 月）。
    func testDailyBriefCrossesMonthAndYear() {
        let newYearEve = date(2026, 12, 31, 23, 30)
        let next = DailyBriefSchedule.nextFireDate(from: newYearEve, calendar: shanghai)
        XCTAssertEqual(shanghai.component(.year, from: next), 2027)
        XCTAssertEqual(shanghai.component(.month, from: next), 1)
        XCTAssertEqual(shanghai.component(.day, from: next), 1)
        XCTAssertEqual(shanghai.component(.hour, from: next), 9)
    }

    /// 恰好 9:00 的时刻：下一次必须是**明天**（否则会在同一分钟内重复排期）。
    func testDailyBriefExactlyAtNineSchedulesTomorrow() {
        let exactlyNine = date(2026, 10, 20, 9, 0)
        let next = DailyBriefSchedule.nextFireDate(from: exactlyNine, calendar: shanghai)
        XCTAssertEqual(shanghai.component(.day, from: next), 21)
    }

    // MARK: - R27：导出文件名口径（日期用注入的日历时区、补零、扩展名匹配）

    func testExportFileNameUsesInjectedCalendarTimezone() {
        // 上海时间 2026-01-05 07:00 = UTC 2026-01-04 23:00：必须按**用户时区**的日期命名
        let localMorning = date(2026, 1, 5, 7, 0)
        let name = ExportNaming.fileName(kind: .transactionsCSV, date: localMorning, calendar: shanghai)
        XCTAssertEqual(name, "语账-账目-2026-01-05.csv")
    }

    func testExportFileNameFormatsAcrossKindsAndZeroPads() {
        let march = date(2026, 3, 7, 12, 0)
        XCTAssertEqual(
            ExportNaming.fileName(kind: .fullBackup, date: march, calendar: shanghai),
            "语账-完整备份-2026-03-07.json"
        )
        XCTAssertEqual(ExportKind.transactionsCSV.fileExtension, "csv")
        XCTAssertEqual(ExportKind.fullBackup.fileExtension, "json")
    }

    // MARK: - R28：降级快照的诚实口径

    func testDegradedSnapshotNeverShowsAmounts() {
        let degraded = WidgetSnapshot.degraded(
            ledgerVersion: 3, ledgerGeneration: 0, updatedAt: date(2026, 10, 20, 12, 0)
        )
        XCTAssertEqual(degraded.safeToSpendText, "—", "数据不可信时不给数字")
        XCTAssertEqual(degraded.monthSpentText, "—")
        XCTAssertNil(degraded.safeToSpendIsApproximate)
        XCTAssertEqual(degraded.dataCompleteness, "degraded")
        XCTAssertNotNil(degraded.completenessNote, "必须告诉用户为什么没有数字")
        XCTAssertEqual(degraded.ledgerVersion, 3, "版本要带上（恢复可信后用来比对）")
    }

    // MARK: - R29：趋势一句话（2% 内算持平；不足两点不给结论）

    func testTrendSummaryToleranceAndSampleGate() {
        let day = date(2026, 10, 20, 12, 0)
        func point(_ text: String, offset: Int) -> WidgetSnapshot.TrendPoint {
            WidgetSnapshot.TrendPoint(day: day.addingTimeInterval(Double(-offset) * 86_400), text: text, approximate: false)
        }
        XCTAssertNil(WidgetSnapshot.trendSummary([point("¥10", offset: 0)]), "一个点不构成趋势")
        XCTAssertNil(WidgetSnapshot.trendSummary(nil))

        let flat = WidgetSnapshot.trendSummary([point("¥100", offset: 1), point("¥101", offset: 0)])
        XCTAssertTrue((flat ?? "").contains("基本持平"), "2% 内的抖动算持平：\(flat ?? "nil")")
        XCTAssertTrue((flat ?? "").contains("2 天"), "样本数要如实说（2 个点不能说成 7 天）：\(flat ?? "nil")")

        let rising = WidgetSnapshot.trendSummary([point("¥100", offset: 1), point("¥130", offset: 0)])
        XCTAssertNotEqual(rising, "最近 7 天基本持平", "涨了 30% 不能算持平")
        XCTAssertTrue((rising ?? "").contains("上升") || (rising ?? "").contains("增加") || (rising ?? "").contains("涨"), rising ?? "")
    }

    // MARK: - R30：V10 新文案里的证据行不会被误当成分类

    func testV10EvidenceLinesDoNotProduceFakeAnswers() {
        let known: Set<String> = ["餐饮", "购物"]
        XCTAssertEqual(AskEvidenceLink.resolve("净值：含外币折算 ¥1,057,600", knownCategories: known), .none,
                       "「净值」不是分类：给箭头会点进空列表")
        XCTAssertEqual(AskEvidenceLink.resolve("外币未折算：HKD（暂缺汇率）", knownCategories: known), .none)
        XCTAssertEqual(AskEvidenceLink.resolve("餐饮：+¥120，贡献 30%", knownCategories: known), .category("餐饮"))
    }
}
