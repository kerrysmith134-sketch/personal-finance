import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 每日洞察的事实包：**AI 能说的东西只能来自这里**。
/// 所以它必须覆盖"最值得说"的几类，并且在没有数据时不说空话。
final class InsightFactsTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private let calendar = Calendar(identifier: .gregorian)

    /// **固定基准日期**：这些断言依赖"当期有数据、基期也有数据"，
    /// 用 `Date()` 写会让测试在跨月那天变红（实测 11/1 通过、11/2 失败）。
    /// 测试的时间永远应该是常量。
    private let reference = Date(timeIntervalSince1970: 1_772_000_000)   // 2026-02-25 前后

    private func tx(_ type: TransactionType, _ minor: Int64, daysAgo: Int = 1,
                    category: CategoryID? = nil, note: String? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: reference.addingTimeInterval(-Double(daysAgo) * 86_400),
            categoryID: category, note: note, source: .manual
        )
    }

    /// 当期：近 3 天；基期：再往前 30 天。两者都比"本月"更稳定。
    private var currentMonth: DateInterval {
        DateInterval(start: reference.addingTimeInterval(-3 * 86_400), end: reference)
    }

    private var lastMonth: DateInterval {
        DateInterval(
            start: reference.addingTimeInterval(-33 * 86_400),
            end: reference.addingTimeInterval(-3 * 86_400)
        )
    }

    func testFactsCoverSpendingAndComposition() {
        let dining = CategoryRecord(id: CategoryID(), name: "餐饮", kind: .expense)
        let transport = CategoryRecord(id: CategoryID(), name: "交通", kind: .expense)
        let facts = InsightFactBuilder.build(
            transactions: [
                tx(.expense, 30_000, daysAgo: 1, category: dining.id),
                tx(.expense, 10_000, daysAgo: 2, category: transport.id),
                // 基期里要有数据，否则 compareWithBaseline 返回 nil、S1 不出现（这是设计）
                tx(.expense, 20_000, daysAgo: 10, category: dining.id),
            ],
            categories: [dining, transport],
            goals: [], recurring: [], forecast: nil,
            current: currentMonth, baseline: lastMonth, reference: reference, calendar: calendar
        )
        let text = facts.rendered()
        XCTAssertTrue(text.contains("S1"), "要有本月支出与基线对比：\(text)")
        XCTAssertTrue(text.contains("S2"), "要有分类构成：\(text)")
        XCTAssertTrue(text.contains("餐饮"), "分类名要出现：\(text)")
        XCTAssertTrue(text.contains("交通"), "分类名要出现：\(text)")
        XCTAssertTrue(text.contains("S7"), "要有数据充分度：\(text)")
    }

    /// 没有基线数据时不编造 S1（"0 元基线"会让差值 = 100%，像异常）。
    func testNoBaselineMeansNoComparisonFact() {
        let facts = InsightFactBuilder.build(
            transactions: [tx(.expense, 30_000, daysAgo: 1)],
            categories: [], goals: [], recurring: [], forecast: nil,
            current: currentMonth,
            baseline: DateInterval(start: reference.addingTimeInterval(30 * 86_400),
                                   duration: 30 * 86_400),
            reference: reference, calendar: calendar
        )
        XCTAssertNil(facts.fact(id: "S1"), "基线区间没有数据就不该给对比结论")
    }

    func testGoalFactPrefersLaggingGoals() {
        let onTrack = GoalDefinition(
            id: GoalID(), name: "旅行", targetMinor: 1_000_000, currency: cny,
            deadline: reference.addingTimeInterval(360 * 86_400),
            createdAt: reference.addingTimeInterval(-360 * 86_400)
        )
        let overdue = GoalDefinition(
            id: GoalID(), name: "房租押金", targetMinor: 2_000_000, currency: cny,
            deadline: reference.addingTimeInterval(-10 * 86_400),
            createdAt: reference.addingTimeInterval(-400 * 86_400)
        )
        let facts = InsightFactBuilder.build(
            transactions: [], categories: [], goals: [onTrack, overdue], recurring: [],
            forecast: nil, current: currentMonth, baseline: lastMonth,
            reference: reference, calendar: calendar
        )
        let text = facts.rendered()
        XCTAssertTrue(text.contains("房租押金"), "落后/逾期的目标优先出现：\(text)")
    }

    /// 事实包不能无限长：模型挑花眼、提示词还贵。
    func testFactsAreCapped() {
        let goals = (0..<12).map {
            GoalDefinition(
                id: GoalID(), name: "目标\($0)", targetMinor: 1_000_000, currency: cny,
                deadline: reference.addingTimeInterval(300 * 86_400),
                createdAt: reference.addingTimeInterval(-30 * 86_400)
            )
        }
        let facts = InsightFactBuilder.build(
            transactions: [tx(.expense, 10_000)],
            categories: [], goals: goals, recurring: [], forecast: nil,
            current: currentMonth, baseline: lastMonth,
            reference: reference, calendar: calendar
        )
        XCTAssertLessThanOrEqual(facts.facts.count, InsightFactBuilder.maxFacts)
    }
}

private enum DiffInterval {
    static func lastMonthStart(calendar: Calendar) -> Date {
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: Date())) ?? Date()
        return calendar.date(byAdding: .month, value: -1, to: monthStart) ?? monthStart
    }
}
