import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 15 轮 TDD：**重复计划的日历边界语料**（月末/闰年/夏令时/时区）。
///
/// 这一块历史上出过问题（月末夹取要从**原始 day** 重算，而不是从上一次夹取后的日期再算），
/// 这里换成一份日历语料一次列全偏差：31 号的账期在 30 天的月份该怎么落、
/// 跨夏令时的一周是不是"同一时刻 + 7 天"、闰日周年怎么算。
final class RecurringCalendarCorpusTests: XCTestCase {
    private func calendar(_ identifier: String) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: identifier)!
        return c
    }
    private let shanghai = "Asia/Shanghai"
    private let newYork = "America/New_York"

    private func date(_ y: Int, _ m: Int, _ d: Int, _ hh: Int = 9, tz: String = "Asia/Shanghai") -> Date {
        calendar(tz).date(from: DateComponents(year: y, month: m, day: d, hour: hh))!
    }

    private func day(_ date: Date, tz: String = "Asia/Shanghai") -> (Int, Int, Int) {
        let c = calendar(tz).dateComponents([.year, .month, .day], from: date)
        return (c.year!, c.month!, c.day!)
    }

    /// **31 号的账期**：30 天的月份夹到月末，回到 31 天的月份必须回到 31 号
    /// （不是"从夹取后的 30 号再往后算"——那会永久漂成 30 号）。
    func testMonthly31ClampsButReturnsTo31() {
        let cadence = RecurrenceCadence.monthly(day: 31)
        var current = date(2026, 1, 31)
        var days: [(Int, Int, Int)] = [day(current)]
        for _ in 0..<5 {
            current = RecurringPlanEngine.nextDue(after: current, cadence: cadence, calendar: calendar(shanghai))
            days.append(day(current))
        }
        XCTAssertEqual(days.map { "\($0.1)/\($0.2)" },
                       ["1/31", "2/28", "3/31", "4/30", "5/31", "6/30"],
                       "31 号的账期要每月都尽量落在 31（夹取只影响该月）")
    }

    /// 闰年 2 月：29 号的账期在 2024 年 2 月要落在 29 号本身。
    func testMonthly29OnLeapFebruary() {
        let cadence = RecurrenceCadence.monthly(day: 29)
        let next = RecurringPlanEngine.nextDue(after: date(2024, 1, 29), cadence: cadence, calendar: calendar(shanghai))
        XCTAssertEqual(day(next).1 * 100 + day(next).2, 229, "2024 是闰年，2 月应有 29 号")
    }

    /// 季度账期同样从原始 day 重算（1/31 → 4/30 → 7/31）。
    func testQuarterlyRecomputesFromOriginalDay() {
        let cadence = RecurrenceCadence.quarterly(day: 31)
        var current = date(2026, 1, 31)
        var days: [String] = [day(current).2].map(String.init)
        for _ in 0..<3 {
            current = RecurringPlanEngine.nextDue(after: current, cadence: cadence, calendar: calendar(shanghai))
            days.append(String(day(current).2))
        }
        XCTAssertEqual(days, ["31", "30", "31", "31"], "1/31 → 4/30 → 7/31 → 10/31")
    }

    /// 跨夏令时的一周：墙钟日期要正好 +7 天（不能因为少/多一小时而落到前一天/后一天）。
    func testWeeklyAcrossDaylightSavingBoundary() {
        let cadence = RecurrenceCadence.weekly(weekday: nil)
        // 2026-03-08 是美国夏令时开始（凌晨跳 1 小时）
        let before = date(2026, 3, 1, 9, tz: newYork)
        let next = RecurringPlanEngine.nextDue(after: before, cadence: cadence, calendar: calendar(newYork))
        XCTAssertEqual(day(next, tz: newYork).2, 8, "应正好是 3 月 8 日：\(day(next, tz: newYork))")
        XCTAssertEqual(calendar(newYork).component(.hour, from: next), 9, "墙钟小时不该被夏令时挪走")

        // 2026-11-01 夏令时结束，同样要落在同一天
        let after = date(2026, 10, 25, 9, tz: newYork)
        let next2 = RecurringPlanEngine.nextDue(after: after, cadence: cadence, calendar: calendar(newYork))
        XCTAssertEqual(day(next2, tz: newYork).2, 1)
        XCTAssertEqual(calendar(newYork).component(.hour, from: next2), 9)
    }

    /// 每日账期跨夏令时：仍然是"下一个日历日"，不是 23/25 小时之后的那一瞬。
    func testDailyAcrossDaylightSavingStaysOnCalendarDay() {
        let cadence = RecurrenceCadence.daily(every: 1)
        let before = date(2026, 3, 7, 22, tz: newYork)
        let next = RecurringPlanEngine.nextDue(after: before, cadence: cadence, calendar: calendar(newYork))
        XCTAssertEqual(day(next, tz: newYork).2, 8)
        XCTAssertEqual(calendar(newYork).component(.hour, from: before), calendar(newYork).component(.hour, from: next),
                       "应保持同一墙钟时刻")
    }

    /// 时区不应改变"账面日期"：同一时刻在两地是不同的一天，但**用同一本日历**算出来的账期日必须稳定。
    func testSameCalendarKeepsDueDayStable() {
        let cadence = RecurrenceCadence.monthly(day: 15)
        let base = date(2026, 5, 15)
        for tz in [shanghai, newYork, "UTC"] {
            let due = RecurringPlanEngine.nextDue(after: base, cadence: cadence, calendar: calendar(tz))
            XCTAssertEqual(day(due, tz: tz).2, 15, "\(tz) 的账期日应是 15")
        }
    }

    /// firstDue：当月账期日已过 → 落到下个月；还没到 → 就是本月那天（含当天）。
    func testFirstDueIncludesTodayAndRollsForwardWhenPast() {
        let cadence = RecurrenceCadence.monthly(day: 20)
        let onTheDay = date(2026, 6, 20)
        XCTAssertEqual(day(RecurringPlanEngine.firstDue(cadence: cadence, from: onTheDay, calendar: calendar(shanghai))).2, 20,
                       "当天应当算作本期的账期日")
        let after = date(2026, 6, 21)
        XCTAssertEqual(day(RecurringPlanEngine.firstDue(cadence: cadence, from: after, calendar: calendar(shanghai))).1, 7,
                       "已经过了 20 号 → 下一个月")
    }

    /// 闰日周年（2/29）：非闰年不能崩、也不该落到 3 月。
    func testLeapDayYearlyAnniversaryDoesNotCrash() {
        let cadence = RecurrenceCadence.yearly(month: 2, day: 29)
        let next = RecurringPlanEngine.nextDue(after: date(2024, 2, 29), cadence: cadence, calendar: calendar(shanghai))
        let (year, month, _) = day(next)
        XCTAssertEqual(year, 2025)
        XCTAssertEqual(month, 2, "非闰年的 2 月应夹到 28 日，不能落到 3 月")
    }
}
