import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 输入条下方展示的示例句子，**每一句都必须真能记成账**。
///
/// 为什么值得一条测试：示例是产品对用户说的话（"你可以这么说"）。
/// 一旦解析器改了，示例变成记不出来的句子，用户点一下只会得到"没听懂"——
/// 与 AskSuggestions 那条"提出的建议都要能落地"是同一个纪律。
final class RecordExamplesTests: XCTestCase {
    func testEveryShortExampleIsParseable() {
        for example in RecordExamples.short {
            let parsed = ChineseRuleParser.parse(example)
            let amount = parsed.extraction.amount
            XCTAssertNotNil(amount, "示例「\(example)」解析不出金额")
            XCTAssertGreaterThan(amount?.minorUnits ?? 0, 0, "示例「\(example)」金额必须为正")
            XCTAssertFalse(parsed.needsCloudCompletion,
                           "示例「\(example)」不该依赖云端补全（离线也要能用）")
        }
    }

    /// 示例的金额与类型要**逐句说清楚**（避免解析器悄悄改了行为，示例却还写着旧数字）。
    func testShortExamplesHaveExpectedAmountsAndTypes() {
        let expected: [(text: String, minor: Int64, type: TransactionType)] = [
            ("咖啡 35", 3_500, .expense),
            ("打车 26", 2_600, .expense),
            ("工资 18000", 1_800_000, .income),
        ]
        // 示例清单与这份期望必须一一对应（加了示例就要加期望，否则这条会失败）。
        XCTAssertEqual(Set(RecordExamples.short), Set(expected.map(\.text)),
                       "示例清单与测试期望不一致：\(RecordExamples.short)")

        for item in expected {
            let parsed = ChineseRuleParser.parse(item.text)
            XCTAssertEqual(parsed.extraction.amount?.minorUnits, item.minor, item.text)
            XCTAssertEqual(parsed.extraction.amount?.currency, .cny, item.text)
            XCTAssertEqual(parsed.extraction.type, item.type, item.text)
        }
    }

    /// 收入示例必须给收入方向（否则「工资 18000」会被记成支出——这是真实出现过的缺陷类）。
    func testIncomeExampleIsNotRecordedAsExpense() {
        let parsed = ChineseRuleParser.parse("工资 18000")
        XCTAssertEqual(parsed.extraction.type, .income)
        XCTAssertNotEqual(parsed.extraction.type, .expense)
    }
}
