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

// MARK: 门牌号 / 非法"日"不能变成记账日期

/// 真实照片踩到的缺陷（芙蓉堂小票）：地址栏「基地东长安街660号陕建航天新天地1」
/// 被 `\d{1,2}[日号]` 从第二个 6 起匹配出「60号」，而"只有日"这个分支没有往返校验，
/// Calendar 把「10 月 60 日」归一化成 **11 月 29 日** —— 记账日期被地址栏推到了下个月。
extension DateResolverTests {
    func testHouseNumberIsNotADayOfMonth() {
        XCTAssertNil(resolve("60号"), "60 号不是合法的月内日期，必须拒绝而不是滚到下个月")
        let parsed = ChineseRuleParser.parse("地址： 基地东长安街660号陕建航天新天地1")
        XCTAssertNil(parsed.extraction.dateExpression,
                     "门牌号不该被当成日期表达式：\(parsed.extraction.dateExpression ?? "nil")")
    }

    /// 全角/长门牌号同理（真实地址里 3–4 位数很常见）。
    func testLongHouseNumbersAreNotDates() {
        for address in ["东长安街660号", "建国路1088号", "长安街100号", "科技路25号院"] {
            let parsed = ChineseRuleParser.parse(address)
            XCTAssertNil(parsed.extraction.dateExpression, "\(address) 不该产出日期表达式")
        }
    }

    /// 合法的"日"照常工作（不能被这次收紧误伤）。
    func testValidDayStillResolves() {
        let (y, m, d, h) = components(resolve("15号"))
        XCTAssertEqual(y, 2026)
        XCTAssertEqual(m, 10)
        XCTAssertEqual(d, 15)
        XCTAssertEqual(h, 12)
        XCTAssertEqual(components(resolve("三号")).2, 3)
    }

    /// 非法日期必须被拒绝（"只有日"分支此前会把它们滚到下个月）。
    func testImpossibleDaysAreRejected() {
        for bad in ["32号", "40号", "99号"] {
            XCTAssertNil(resolve(bad), "\(bad) 不存在，必须拒绝")
        }
    }
}
