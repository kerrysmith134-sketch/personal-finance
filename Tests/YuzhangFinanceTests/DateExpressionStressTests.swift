import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 日期表达压力语料：**走完整链路**（解析器提取 dateExpression → DateResolver 解析成日期）。
///
/// 为什么连链路一起测：日期错有两种错法——解析器没提取出时间词，或提取了但解析器认不出。
/// 只测其中一层会漏掉另一种。这里断言用户能看到的结果：这句话最终落在哪一天。
///
/// 期望值一律用相对参考日算出来，不硬编码日期（否则换参考日就全错，测试变成噪声）。
final class DateExpressionStressTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()

    /// 固定在周三（2026-10-21 是周三），便于验证「周三」类语义。
    private lazy var reference: Date = calendar.date(from: DateComponents(
        year: 2026, month: 10, day: 21, hour: 15, minute: 30
    ))!

    private func resolved(_ sentence: String) -> Date? {
        let expression = ChineseRuleParser.parse(sentence).extraction.dateExpression
        return DateResolver.resolve(expression: expression, reference: reference, timeZone: calendar.timeZone)
    }

    private func dayOffset(_ date: Date?) -> Int? {
        guard let date else { return nil }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: reference), to: calendar.startOfDay(for: date)).day
        return days
    }

    // MARK: - 相对日

    func testRelativeDayWords() {
        let cases: [(String, Int)] = [
            ("昨天咖啡 35", -1),
            ("前天打车 23", -2),
            ("大前天买书 45", -3),
            ("今天午饭 25", 0),
        ]
        var failures: [String] = []
        for (sentence, expected) in cases {
            let actual = dayOffset(resolved(sentence))
            if actual != expected {
                failures.append("[相对日] 「\(sentence)」：期望偏移 \(expected)，实际 \(actual.map(String.init) ?? "nil")")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// 时段词要落到当天、并带上正确的小时（昨晚=前一天20点）。
    func testTimeOfDayWords() {
        var failures: [String] = []
        let expectations: [(String, Int, Int)] = [   // sentence, dayOffset, hour
            ("昨晚吃饭 88", -1, 20),
            ("今早咖啡 15", 0, 8),
            ("昨天晚上吃饭 88", -1, 20),
            ("今天中午吃饭 30", 0, 12),
        ]
        for (sentence, expectedOffset, expectedHour) in expectations {
            guard let date = resolved(sentence) else {
                failures.append("[时段] 「\(sentence)」：没解析出日期")
                continue
            }
            let offset = dayOffset(date)
            let hour = calendar.component(.hour, from: date)
            if offset != expectedOffset || hour != expectedHour {
                failures.append("[时段] 「\(sentence)」：期望 偏移\(expectedOffset) 时\(expectedHour)点，实际 偏移\(offset.map(String.init) ?? "nil") 时\(hour)点")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: - 周几语义（含今天）

    func testWeekdayWords() {
        var failures: [String] = []
        // 参考日是周三。语义：裸「周X」= 最近一次（含今天）
        let expectations: [(String, Int)] = [
            ("周三健身 100", 0),          // 今天就是周三
            ("周二健身 100", -1),
            ("周五聚餐 200", -5),         // 上周五（最近一次已发生）
            ("上周三聚餐 200", -7),
            ("下周三体检 800", 7),
            ("星期六看电影 68", -4),      // 最近一次周六（参考日周三 → 4 天前）
        ]
        for (sentence, expected) in expectations {
            let actual = dayOffset(resolved(sentence))
            if actual != expected {
                failures.append("[周几] 「\(sentence)」：期望偏移 \(expected)，实际 \(actual.map(String.init) ?? "nil")")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: - 月/日 表达

    func testMonthDayExpressions() {
        var failures: [String] = []
        let expectations: [(String, Int, Int)] = [   // sentence, month, day
            ("3号交房租 3500", 10, 3),
            ("15号还款 500", 10, 15),
            ("10月5日买菜 60", 10, 5),
            ("这个月15号交房租 3500", 10, 15),
            ("上个月8号交电费 88", 9, 8),
        ]
        for (sentence, expectedMonth, expectedDay) in expectations {
            guard let date = resolved(sentence) else {
                failures.append("[月日] 「\(sentence)」：没解析出日期")
                continue
            }
            let components = calendar.dateComponents([.month, .day], from: date)
            if components.month != expectedMonth || components.day != expectedDay {
                failures.append("[月日] 「\(sentence)」：期望 \(expectedMonth)月\(expectedDay)日，实际 \(components.month ?? -1)月\(components.day ?? -1)日")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// 中文数字日期（「十五号」）与不带「日/号」的月日写法。
    func testChineseNumeralDatesAndLooseForms() {
        var failures: [String] = []
        let expectations: [(String, Int, Int)] = [
            ("十五号交房租 3500", 10, 15),
            ("三号交房租 3500", 10, 3),
        ]
        for (sentence, expectedMonth, expectedDay) in expectations {
            guard let date = resolved(sentence) else {
                failures.append("[中文日期] 「\(sentence)」：没解析出日期")
                continue
            }
            let components = calendar.dateComponents([.month, .day], from: date)
            if components.month != expectedMonth || components.day != expectedDay {
                failures.append("[中文日期] 「\(sentence)」：期望 \(expectedMonth)月\(expectedDay)日，实际 \(components.month ?? -1)月\(components.day ?? -1)日")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    // MARK: - 相对月/年

    func testRelativeMonthAndYear() {
        var failures: [String] = []
        // 上个月：月份应为 9 月
        if let date = resolved("上个月电费 88") {
            let month = calendar.component(.month, from: date)
            if month != 9 { failures.append("[相对月] 「上个月电费 88」：期望 9 月，实际 \(month) 月") }
        } else {
            failures.append("[相对月] 「上个月电费 88」：没解析出日期")
        }
        // 去年：年份应为 2025
        if let date = resolved("去年体检 1200") {
            let year = calendar.component(.year, from: date)
            if year != 2025 { failures.append("[相对年] 「去年体检 1200」：期望 2025 年，实际 \(year) 年") }
        } else {
            failures.append("[相对年] 「去年体检 1200」：没解析出日期")
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// 不应把金额/数量当日期，也不该把日期当金额（交叉污染）。
    func testDateAndAmountDoNotPolluteEachOther() {
        var failures: [String] = []
        let cases: [(String, Int64)] = [
            ("昨天咖啡 35", 3_500),
            ("3号交房租 3500", 350_000),
            ("10月5日买菜 60", 6_000),
            ("15号还款 500", 50_000),
        ]
        for (sentence, expectedAmount) in cases {
            let extraction = ChineseRuleParser.parse(sentence).extraction
            if extraction.amount?.minorUnits != expectedAmount {
                failures.append("[交叉污染] 「\(sentence)」：期望金额 \(expectedAmount)，实际 \(extraction.amount.map { String($0.minorUnits) } ?? "nil")")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }
}
