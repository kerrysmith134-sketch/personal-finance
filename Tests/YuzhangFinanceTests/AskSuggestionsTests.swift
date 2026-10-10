import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 追问建议的**不变量**：提出的每一条都必须真能答。
///
/// 背景：这些气泡是"点一下就该有答案"的承诺。之前它们是手写数组，
/// 其中一大半在路由里落到 `.unknown`——用户点「和上月比怎么样」「多久能恢复」，
/// 得到的是"换个问法试试"。承诺与能力不符，比"少给几个建议"糟糕得多。
/// 这组测试就是让这种偏差无法再悄悄回来。
final class AskSuggestionsTests: XCTestCase {

    /// **核心不变量**：任何意图下的追问建议都必须可回答。
    func testEverySuggestionIsAnswerable() {
        var deadEnds: [String] = []
        for intent in [AskIntent.howMuchSpent, .howMuchIncome, .netFlow, .whySpendingMore, .safeToSpend, .unknown] {
            for suggestion in AskSuggestions.followUps(after: intent) {
                if !AskSuggestions.isAnswerable(suggestion) {
                    deadEnds.append("\(intent.rawValue) → 「\(suggestion)」（路由结果 \(AskEngine.route(suggestion).rawValue)）")
                }
            }
        }
        XCTAssertTrue(deadEnds.isEmpty, "追问建议里有死胡同：\n" + deadEnds.joined(separator: "\n"))
    }

    /// 决策/场景之后的追问同样不能是死胡同。
    func testDecisionFollowUpsAreAnswerable() {
        var deadEnds: [String] = []
        for suggestion in AskSuggestions.followUpsAfterDecisionOrScenario where !AskSuggestions.isAnswerable(suggestion) {
            deadEnds.append("「\(suggestion)」")
        }
        XCTAssertTrue(deadEnds.isEmpty, "决策后的追问有死胡同：\n" + deadEnds.joined(separator: "\n"))
    }

    /// 每个意图都要给出至少两条建议（否则"继续问"区会显得空）。
    func testEveryIntentOffersSomething() {
        for intent in [AskIntent.howMuchSpent, .howMuchIncome, .netFlow, .whySpendingMore, .safeToSpend] {
            let suggestions = AskSuggestions.followUps(after: intent)
            XCTAssertGreaterThanOrEqual(suggestions.count, 2, "\(intent.rawValue) 的建议太少：\(suggestions)")
        }
    }

    /// 建议里不该出现"别人家的话术"——只给本 App 真有的能力（比如别承诺图表、导出等未在 Ask 里实现的）。
    func testSuggestionsStayWithinAskCapabilities() {
        let allowedKeywords = ["花", "收入", "结余", "还能花", "分类", "上月", "消费", "支出"]
        for intent in [AskIntent.howMuchSpent, .howMuchIncome, .netFlow, .whySpendingMore, .safeToSpend] {
            for suggestion in AskSuggestions.followUps(after: intent) {
                XCTAssertTrue(allowedKeywords.contains { suggestion.contains($0) },
                              "「\(suggestion)」看起来超出了 Ask 的能力范围")
            }
        }
    }

    // MARK: - 新增路由的覆盖

    /// 「和上月比怎么样」「哪个分类花得最多」这类问法必须能答——
    /// 它们的答案就是 whySpendingMore（基线对比 + 分类贡献）。
    func testComparisonAndCategoryQuestionsRoute() {
        let cases = ["和上月比怎么样", "比上月怎么样", "哪个分类花得最多", "哪个分类涨得最多", "这个月涨最多的是什么"]
        for question in cases {
            XCTAssertEqual(AskEngine.route(question), .whySpendingMore, "「\(question)」应能落到对比/归因")
        }
    }

    /// 答得出来还不行——回答里要真的包含对比与分类信息（否则只是换个理由回到"花了多少"）。
    func testWhyAnswerActuallyContainsComparisonAndCategories() {
        let dining = CategoryID()
        let categories = [CategoryRecord(id: dining, name: "餐饮")]
        var transactions: [Transaction] = []
        let calendar = Calendar(identifier: .gregorian)
        // 过去三个月：餐饮 300/月；本月：餐饮 900（明显上涨）
        for month in [7, 8, 9] {
            for day in 1...10 {
                let date = calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
                transactions.append(Transaction(
                    accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: 3_000, currency: .cny),
                    occurredAt: date, categoryID: dining, source: .manual
                ))
            }
        }
        let reference = calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 15))!
        for day in 1...15 {
            let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 12))!
            transactions.append(Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: 6_000, currency: .cny),
                occurredAt: date, categoryID: dining, source: .manual
            ))
        }
        let answer = AskEngine.answer(
            "哪个分类花得最多",
            context: AskContext(transactions: transactions, categories: categories, currency: .cny, timeZone: calendar.timeZone),
            reference: reference, calendar: calendar
        )
        XCTAssertEqual(answer.intent, .whySpendingMore)
        XCTAssertTrue(answer.headline.contains("餐饮"), "应点名分类：\(answer.headline)")
        XCTAssertTrue(answer.headline.contains("高") || answer.headline.contains("低"), "应给出与基线的对比：\(answer.headline)")
    }
}
