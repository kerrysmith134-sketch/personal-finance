import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// DateResolver 确定性测试（INV-17）：固定 reference + 固定时区。
/// 规则冻结：早上/上午=08:00，中午=12:00，下午=15:00，晚上=20:00，半夜=23:00，仅日期=12:00。
final class DateResolverTests: XCTestCase {
    private let timeZone = TimeZone(identifier: "Asia/Shanghai")!
    /// 2026-10-08 12:00 +08:00
    private var reference: Date {
        var comps = DateComponents()
        comps.year = 2026; comps.month = 10; comps.day = 8; comps.hour = 12
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.date(from: comps)!
    }

    private func resolve(_ expression: String?) -> Date? {
        DateResolver.resolve(expression: expression, reference: reference, timeZone: timeZone)
    }

    private func components(_ date: Date?) -> (Int, Int, Int, Int) {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour], from: date!)
        return (c.year!, c.month!, c.day!, c.hour!)
    }

    func testBareReference() {
        XCTAssertNil(resolve(nil))
        XCTAssertEqual(resolve("今天"), reference)
    }

    func testYesterdayEvening() {
        // 昨天晚上 → 2026-10-07 20:00
        let (y, m, d, h) = components(resolve("昨天晚上"))
        XCTAssertEqual((y, m, d, h).0, 2026)
        XCTAssertEqual(m, 10)
        XCTAssertEqual(d, 7)
        XCTAssertEqual(h, 20)
    }

    func testTodayNoon() {
        let (_, _, d, h) = components(resolve("中午"))
        XCTAssertEqual(d, 8)
        XCTAssertEqual(h, 12)
    }

    func testDayOnlyDefaultsToNoon() {
        let (_, _, d, h) = components(resolve("前天"))
        XCTAssertEqual(d, 6)
        XCTAssertEqual(h, 12)
    }

    func testLastMonth() {
        let (y, m, _, _) = components(resolve("上个月"))
        XCTAssertEqual(y, 2026)
        XCTAssertEqual(m, 9)
    }

    func testExplicitDate() {
        // 10月12日（reference 10-08，未来 → 保持今年语义按「最近一次」应为过去 → 但规则冻结：未来取去年）
        let (y, m, d, _) = components(resolve("10月12日"))
        XCTAssertEqual(m, 10)
        XCTAssertEqual(d, 12)
        // 10-12 > 10-08 → 去年
        XCTAssertEqual(y, 2025)
    }

    func testLastNightAbbreviated() {
        let (_, _, d, h) = components(resolve("昨晚"))
        XCTAssertEqual(d, 7)
        XCTAssertEqual(h, 20)
    }

    func testMorningHour() {
        let (_, _, _, h) = components(resolve("今天早上"))
        XCTAssertEqual(h, 8)
    }
}
