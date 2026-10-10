import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Ask 路由压力语料：真实问法 → 期望意图。
///
/// 动机与解析器语料相同：**关键词表只写了"书面说法"**，而用户说的是人话。
/// 路由错一个词，回答就完全跑偏（问"还能花多少"却回"本月花了多少"——数字对、问题不对，
/// 用户会觉得"它没听懂"）。这里把常见问法列全，一次暴露所有漏网。
final class AskRoutingStressTests: XCTestCase {
    private typealias Intent = AskIntent

    private var routing: [(String, Intent)] {
        [
            // MARK: 花了多少
            ("我这个月花了多少", .howMuchSpent),
            ("这个月花了多少钱", .howMuchSpent),
            ("花了多少", .howMuchSpent),
            ("本月支出多少", .howMuchSpent),
            ("我最近消费了多少", .howMuchSpent),
            ("这周花了多少", .howMuchSpent),
            ("今天花了多少钱", .howMuchSpent),

            // MARK: 收入多少
            ("我这个月收入多少", .howMuchIncome),
            ("收入多少", .howMuchIncome),
            ("这个月赚了多少", .howMuchIncome),
            ("工资到账多少", .howMuchIncome),
            ("我这个月进账多少", .howMuchIncome),

            // MARK: 结余
            ("这个月结余多少", .netFlow),
            ("这个月剩多少钱", .netFlow),
            ("这个月能存多少", .netFlow),

            // MARK: 为什么花这么多
            ("为什么这个月花了这么多", .whySpendingMore),
            ("怎么这个月花这么多", .whySpendingMore),
            ("这个月花多了吧", .whySpendingMore),

            // MARK: 「还能花多少」——最常见的问法，必须有明确归属
            ("我还能花多少", .safeToSpend),
            ("我还能花多少钱", .safeToSpend),
            ("还能花吗", .safeToSpend),
            ("这个月还能花多少", .safeToSpend),
            ("可以放心花多少", .safeToSpend),
        ]
    }

    func testRoutingCoversRealPhrasings() {
        var failures: [String] = []
        for (question, expected) in routing {
            let actual = AskEngine.route(question)
            if actual != expected {
                failures.append("[路由] 「\(question)」：期望 \(expected.rawValue)，实际 \(actual.rawValue)")
            }
        }
        XCTAssertTrue(failures.isEmpty, "路由不一致 \(failures.count)/\(routing.count) 项：\n" + failures.joined(separator: "\n"))
    }

    /// 每个意图都必须能被答出来（不能路由到了却没有对应答案）。
    func testEveryIntentIsAnswerable() {
        var failures: [String] = []
        let context = AskContext(
            transactions: [], categories: [], currency: .cny
        )
        for (question, intent) in routing where intent != .unknown {
            let answer = AskEngine.answer(question, context: context, reference: Date())
            if answer.keyMetrics.isEmpty, answer.headline.isEmpty {
                failures.append("[作答] 「\(question)」（\(intent.rawValue)）没有产出任何内容")
            }
        }
        XCTAssertTrue(failures.isEmpty, "不可作答 \(failures.count) 项：\n" + failures.joined(separator: "\n"))
    }
}
