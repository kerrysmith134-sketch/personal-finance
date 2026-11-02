import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 事实包是"AI 能说的一切"。它必须在**没有数据时也不说谎**，
/// 在数据稀疏时宁可少给一条事实，也不能给一条错的。
final class InsightFactsEdgeCaseTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private let calendar = Calendar(identifier: .gregorian)
    private let reference = Date(timeIntervalSince1970: 1_772_000_000)

    private var current: DateInterval {
        DateInterval(start: reference.addingTimeInterval(-3 * 86_400), end: reference)
    }
    private var baseline: DateInterval {
        DateInterval(
            start: reference.addingTimeInterval(-33 * 86_400),
            end: reference.addingTimeInterval(-3 * 86_400)
        )
    }

    private func tx(
        _ type: TransactionType, _ minor: Int64, daysAgo: Int, category: CategoryID? = nil,
        note: String? = nil, merchant: MerchantID? = nil
    ) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: reference.addingTimeInterval(-Double(daysAgo) * 86_400),
            merchantID: merchant, categoryID: category, note: note, source: .manual
        )
    }

    private func build(
        _ transactions: [Transaction],
        categories: [CategoryRecord] = [],
        goals: [GoalDefinition] = [],
        recurring: [RecurringSeries] = [],
        forecast: ExpenseForecast? = nil
    ) -> InsightFacts {
        InsightFactBuilder.build(
            transactions: transactions, categories: categories, goals: goals,
            recurring: recurring, forecast: forecast,
            current: current, baseline: baseline, currency: cny,
            reference: reference, calendar: calendar
        )
    }

    // 第 13 轮：空账本只应该有"数据充分度"一条，且绝不崩。
    func testEmptyLedgerProducesOnlyCoverageFact() {
        let facts = build([])
        XCTAssertEqual(facts.facts.count, 1, "空账本不该编出支出/预测事实：\(facts.rendered())")
        XCTAssertEqual(facts.facts.first?.id, "S7")
        XCTAssertTrue(facts.facts.first?.text.contains("0 天") == true, "要如实说覆盖 0 天")
    }

    // 第 14 轮：分类构成按**当期总支出**算占比，两分类应合计 100%。
    func testCategorySharesSumToHundred() {
        let dining = CategoryRecord(id: CategoryID(), name: "餐饮")
        let transport = CategoryRecord(id: CategoryID(), name: "交通")
        let facts = build(
            [
                tx(.expense, 3_000, daysAgo: 1, category: dining.id),
                tx(.expense, 1_000, daysAgo: 2, category: transport.id),
            ],
            categories: [dining, transport]
        )
        let s2 = facts.fact(id: "S2")?.text ?? ""
        XCTAssertTrue(s2.contains("75%"), "餐饮应占 75%：\(s2)")
        XCTAssertTrue(s2.contains("25%"), "交通应占 25%：\(s2)")
    }

    // 第 15 轮：有预测就带上分位区间与"按几天速度"的依据。
    func testForecastFactCarriesBasisAndRange() {
        let forecast = ExpenseForecast(
            p10Minor: 10_000, p50Minor: 20_000, p90Minor: 30_000,
            currency: cny, days: 30, basedOnDays: 11
        )
        let facts = build([tx(.expense, 5_000, daysAgo: 1)], forecast: forecast)
        let s3 = facts.fact(id: "S3")?.text ?? ""
        XCTAssertTrue(s3.contains("11 天"), "要说明依据了多少天：\(s3)")
        XCTAssertTrue(s3.contains("¥200"), "要含 P50：\(s3)")
        XCTAssertTrue(s3.contains("¥100") && s3.contains("¥300"), "要含区间两端：\(s3)")
    }

    // 第 16 轮：目标最多给两条（注意力预算，不是列表页）。
    func testGoalsAreCappedAtTwo() {
        let goals = (0..<5).map { index in
            GoalDefinition(
                id: GoalID(), name: "目标\(index)", targetMinor: 1_000_000, currency: cny,
                deadline: reference.addingTimeInterval(Double(30 + index) * 86_400),
                createdAt: reference.addingTimeInterval(-30 * 86_400)
            )
        }
        let facts = build([], goals: goals)
        let goalFacts = facts.facts.filter { $0.id == "S4" }
        XCTAssertEqual(goalFacts.count, 2, "目标事实最多两条：\(facts.rendered())")
    }

    // 第 17 轮：订阅月均按周期折算（90 天一次的 3000 元 ≈ 每月 1000 元）。
    func testSubscriptionMonthlyEstimateUsesInterval() {
        let series = RecurringSeries(
            merchantID: MerchantID(), kind: .subscription, medianAmountMinor: 300_000,
            currency: cny, intervalDays: 90, occurrences: 3,
            lastOccurredAt: reference.addingTimeInterval(-20 * 86_400),
            nextExpectedAt: reference.addingTimeInterval(70 * 86_400)
        )
        let facts = build([], recurring: [series])
        let s5 = facts.fact(id: "S5")?.text ?? ""
        XCTAssertTrue(s5.contains("¥1,000"), "90 天 3000 元应折算成每月约 1000：\(s5)")
    }

    // 第 18 轮：近 7 天最大一笔只看支出（退款/收入不算"最大一笔"）。
    func testWeeklyLargestIgnoresRefundsAndIncome() {
        let facts = build([
            tx(.expense, 8_000, daysAgo: 2, note: "吃饭"),
            tx(.refund, 50_000, daysAgo: 15),     // 更早、且在当期之外
            tx(.income, 900_000, daysAgo: 1),
        ])
        let s6 = facts.fact(id: "S6")?.text ?? ""
        XCTAssertTrue(s6.contains("¥80"), "应取支出那笔：\(s6)")
        XCTAssertFalse(s6.contains("¥9,000"), "收入不该被当成最大支出：\(s6)")
    }
}
