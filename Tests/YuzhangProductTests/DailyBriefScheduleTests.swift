import XCTest
import Foundation
@testable import YuzhangProduct

/// 第 30 轮 TDD：**每日简报的推送时点**。
///
/// 缺陷来源：实现是"用户打开 App 之后 60 秒"推一条。
/// 那一刻用户**正看着 App**，首页「需要你注意」已经有同样的内容——纯打扰；
/// 深夜打开也会 1 分钟后弹出来。简报应当是"早上看一眼"的东西。
final class DailyBriefScheduleTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ hh: Int, _ mm: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hh, minute: mm))!
    }

    /// 早上 9 点前打开 → 今天 9:00 推。
    func testSchedulesTodayWhenBeforeNine() {
        let now = date(2026, 10, 20, 7, 30)
        let fire = DailyBriefSchedule.nextFireDate(from: now, calendar: calendar)
        XCTAssertEqual(calendar.component(.day, from: fire), 20)
        XCTAssertEqual(calendar.component(.hour, from: fire), 9)
        XCTAssertEqual(calendar.component(.minute, from: fire), 0)
        XCTAssertGreaterThan(fire, now)
    }

    /// 已经过了 9 点 → 明天 9:00（**不会**在用户此刻打开 App 后立刻弹）。
    func testSchedulesTomorrowWhenAfterNine() {
        let now = date(2026, 10, 20, 23, 10)      // 深夜打开 App
        let fire = DailyBriefSchedule.nextFireDate(from: now, calendar: calendar)
        XCTAssertEqual(calendar.component(.day, from: fire), 21, "深夜不该立刻弹，改到明早")
        XCTAssertEqual(calendar.component(.hour, from: fire), 9)
        XCTAssertGreaterThan(fire.timeIntervalSince(now), 8 * 3_600, "至少 8 小时之后")
    }

    /// 恰好 9:00 打开 → 排到明天（避免"刚打开就弹"）。
    func testExactlyNineSchedulesTomorrow() {
        let now = date(2026, 10, 20, 9, 0)
        let fire = DailyBriefSchedule.nextFireDate(from: now, calendar: calendar)
        XCTAssertEqual(calendar.component(.day, from: fire), 21)
    }

    /// 跨月/跨年边界也不能出错。
    func testMonthAndYearBoundary() {
        let lastOfMonth = date(2026, 10, 31, 22, 0)
        let fire = DailyBriefSchedule.nextFireDate(from: lastOfMonth, calendar: calendar)
        XCTAssertEqual(calendar.component(.month, from: fire), 11)
        XCTAssertEqual(calendar.component(.day, from: fire), 1)

        let lastOfYear = date(2026, 12, 31, 23, 0)
        let newYear = DailyBriefSchedule.nextFireDate(from: lastOfYear, calendar: calendar)
        XCTAssertEqual(calendar.component(.year, from: newYear), 2027)
        XCTAssertEqual(calendar.component(.month, from: newYear), 1)
        XCTAssertEqual(calendar.component(.day, from: newYear), 1)
    }

    /// 时点口径是 9:00（产品语义：早上看一眼）。
    func testScheduleConstants() {
        XCTAssertEqual(DailyBriefSchedule.hour, 9)
        XCTAssertEqual(DailyBriefSchedule.minute, 0)
        let components = DailyBriefSchedule.triggerComponents(calendar: calendar)
        XCTAssertEqual(components.hour, 9)
        XCTAssertEqual(components.minute, 0)
    }
}
