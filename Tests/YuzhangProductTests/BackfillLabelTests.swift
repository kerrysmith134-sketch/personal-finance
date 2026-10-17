import XCTest
@testable import YuzhangProduct

/// **补记标签**（TDD）：日期不是今天时要显眼标出来。
///
/// 副标题里本来就有日期，但**"今天"和"昨天"看起来一样**——用户扫一眼不会注意。
/// 而"忘的账记成了今天"会让**月度统计串期**：当时看不见，月底才发现。
final class BackfillLabelTests: XCTestCase {
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()
    private let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d"
        return formatter
    }()
    private let now: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 15))!
    }()

    private func label(_ offsetDays: Int?) -> String? {
        let date = offsetDays.flatMap { calendar.date(byAdding: .day, value: $0, to: now) }
        return TransactionListBuilder.backfillLabel(
            for: date, now: now, calendar: calendar, formatter: formatter
        )
    }

    /// 今天不标（标了就成噪声，每笔都带）。
    func testTodayIsNotLabelled() {
        XCTAssertNil(label(0), "今天的账不该出现补记标签")
    }

    /// 昨天/前天/更早都要标，并带上日期（用户要能立刻核对是哪天）。
    func testBackfilledDaysAreLabelledWithTheirDate() {
        XCTAssertEqual(label(-1), "补记 10/13")
        XCTAssertEqual(label(-2), "补记 10/12")
        XCTAssertEqual(label(-40), "补记 9/4")
    }

    /// 未来的日期也标（用户可能说要记下个月的那笔——同样不该被当成"今天"）。
    func testFutureDatesAreAlsoLabelled() {
        XCTAssertEqual(label(1), "补记 10/15")
    }

    /// 没有日期就不标（草稿还没解析出日期时不该凭空出现标签）。
    func testMissingDateIsNotLabelled() {
        XCTAssertNil(label(nil))
    }

    /// 判定必须用**注入的日历**（不能用 `.current`）——否则测试会随运行时区飘。
    func testLabelUsesInjectedCalendarNotCurrent() {
        var tokyo = Calendar(identifier: .gregorian)
        tokyo.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        // 上海 10/14 15:00 = 东京 10/14 16:00；用东京日历看"今天"仍是 10/14
        let alsoToday = TransactionListBuilder.backfillLabel(
            for: now, now: now, calendar: tokyo, formatter: formatter
        )
        XCTAssertNil(alsoToday, "同一时刻在另一时区也应当被判为'今天'")
    }
}
