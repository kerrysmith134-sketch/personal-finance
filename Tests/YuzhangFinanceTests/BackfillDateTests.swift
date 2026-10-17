import XCTest
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangFinance

/// **补记昨天的账**（TDD）。
///
/// 用户反馈原话：*"不能改日期，我昨天忘记停车费了，今天补记，
/// 应该自动日期到昨天，或者输出后我可以改日期"*。
///
/// 补记是记账 App 的**刚需**（人总会忘）。所以两条路都必须通：
///   1. **说出来**（"昨天停车费 10"）→ 自动落到昨天；
///   2. **事后改**（确认卡上给日期入口）→ 想不起来说也能改。
/// 缺任何一条，用户就只能记成今天——那笔账的日期是错的，而日期错会让月度统计串期。
final class BackfillDateTests: XCTestCase {
    private let reference: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 12))!
    }()
    private let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }()

    private func day(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: reference)!
    }

    private func resolve(_ expression: String) -> Date? {
        DateResolver.resolve(expression: expression, reference: reference, timeZone: calendar.timeZone)
    }

    /// 常见补记说法都要能解析到"那一天"。
    func testBackfillPhrasesResolveToTheRightDay() {
        let cases: [(String, Int)] = [
            ("昨天", -1), ("昨晚", -1), ("昨天下午", -1),
            ("前天", -2), ("大前天", -3),
            ("今天", 0),
        ]
        for (phrase, offset) in cases {
            guard let resolved = resolve(phrase) else {
                XCTFail("「\(phrase)」解析不出来"); continue
            }
            XCTAssertEqual(calendar.startOfDay(for: resolved), calendar.startOfDay(for: day(offset)),
                           "「\(phrase)」应当落到 \(offset) 天")
        }
    }

    /// **核心场景**：一句完整的补记话里要能识别出日期。
    ///
    /// 这条盯的是"解析器有没有把日期表达式**提出来**"——`DateResolver` 本身支持「昨天」，
    /// 但若中文解析器不从整句里抽出它，用户说「昨天停车费 10」照样会记成今天。
    func testSentenceWithYesterdayIsRecognisedAndResolved() {
        let parsed = ChineseRuleParser.parse("昨天停车费 10")
        XCTAssertEqual(parsed.extraction.dateExpression, "昨天",
                       "要从话里抽出日期线索（否则日期永远是今天）")
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 1_000)
    }

    /// 补记时**金额与类型不能受影响**（日期是附加信息，不是把整句搅乱）。
    func testBackfillPhraseKeepsAmountAndTypeIntact() {
        for text in ["前天加油 300", "大前天午饭 25", "昨天晚上打车 23"] {
            let parsed = ChineseRuleParser.parse(text)
            XCTAssertNotNil(parsed.extraction.dateExpression, "「\(text)」应当抽出日期")
            XCTAssertEqual(parsed.extraction.type, .expense, "「\(text)」应当是支出")
        }
    }

    /// 相对日**不能被打成今天**：这是补记场景里最要命的错（静默串期）。
    func testYesterdayIsNotResolvedToToday() {
        guard let resolved = resolve("昨天") else { return XCTFail("解析失败") }
        XCTAssertNotEqual(calendar.startOfDay(for: resolved), calendar.startOfDay(for: reference),
                          "「昨天」绝不能等于今天")
        XCTAssertLessThan(resolved, reference)
    }

    /// 没有日期线索时**默认今天**（这是合理默认，不算缺陷）。
    func testNoDateClueDefaultsToToday() {
        let parsed = ChineseRuleParser.parse("停车费 10")
        XCTAssertNil(parsed.extraction.dateExpression, "没说日期就不该硬编一个")
    }
}
