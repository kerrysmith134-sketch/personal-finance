import XCTest
@testable import YuzhangProduct

/// **每周摘要的触发时间**（TDD · 第 11 轮）。
///
/// 这类"周几几点"的逻辑错了不会崩，而是**通知永远不来**——
/// 用户以为开了、实际什么都没发生（而上架后很难发现）。
final class WeeklyScheduleTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    /// 必须是**周日 20:00**（这是产品承诺："每周日晚 8 点"）。
    func testTriggerIsSundayAtEightPM() {
        let components = WeeklySummarySchedule.triggerComponents(calendar: calendar)
        XCTAssertEqual(components.weekday, 1, "Calendar 的 weekday=1 是周日")
        XCTAssertEqual(components.hour, 20)
        XCTAssertEqual(components.minute, 0)
        XCTAssertEqual(WeeklySummarySchedule.weekday, 1)
        XCTAssertEqual(WeeklySummarySchedule.hour, 20)
    }

    /// 关键：这组 components 必须能**真的解析出下一个周日 20:00**。
    ///
    /// 若解析不出来（例如 components 里塞了不该有的字段），
    /// 通知就永远不触发——而界面上开关是"已开启"。
    func testComponentsResolveToARealSundayEvening() {
        let components = WeeklySummarySchedule.triggerComponents(calendar: calendar)
        let now = calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 12))!
        let next = calendar.nextDate(
            after: now, matching: components,
            matchingPolicy: .nextTimePreservingSmallerComponents
        )
        guard let next else { return XCTFail("这组 components 解析不出任何时间——通知将永远不触发") }
        XCTAssertEqual(calendar.component(.weekday, from: next), 1, "必须落在周日：\(next)")
        XCTAssertEqual(calendar.component(.hour, from: next), 20, "必须是 20 点：\(next)")
        XCTAssertGreaterThan(next, now)
    }

    /// 固定标识符：再开启是**替换**、关闭能**取消**（否则会叠加多条）。
    func testIdentifierIsStable() {
        XCTAssertEqual(WeeklySummarySchedule.identifier, "yuzhang.weekly-summary")
        XCTAssertFalse(WeeklySummarySchedule.identifier.isEmpty)
    }
}
