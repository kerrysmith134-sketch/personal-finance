import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance

/// **预算建议**（TDD）：按"你实际怎么花 + 你的目标"自动算出该给多少额度。
///
/// 用户的要求是"预算太传统了，别让我一个个手填"。
/// 但自动化在这里极易变成"武断"——所以这组测试的重点是**边界上的诚实**：
/// 数据不够时说数据不够、收入未知时不编收入、建议合计超过可用额度时说明原因。
final class BudgetSuggestionEngineTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    /// 参考时刻：2026-10-14（则完整月窗口 = 7、8、9 月）
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 12))! }
    private func at(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    private func expense(_ minor: Int64, _ date: Date, category: CategoryID, type: TransactionType = .expense) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: date, categoryID: category, source: .manual
        )
    }

    private func category(_ name: String) -> CategoryRecord {
        CategoryRecord(id: CategoryID(), name: name, kind: .expense)
    }

    private func plan(
        _ transactions: [Transaction], categories: [CategoryRecord],
        goals: [GoalDefinition] = [], income: IncomeModel? = nil
    ) -> BudgetSuggestionPlan {
        BudgetSuggestionEngine.plan(
            transactions: transactions, categories: categories, goals: goals,
            incomeModel: income, now: now, calendar: calendar, currency: .cny
        )
    }

    // MARK: 数据不够时不编数

    /// **只有 1 个月记录 → 不给建议，并如实说明**（而不是拿单月当常态）。
    func testSingleMonthIsNotEnoughForASuggestion() {
        let grocery = category("日用")
        let result = plan([expense(30_000, at(2026, 9, 5), category: grocery.id)], categories: [grocery])

        XCTAssertTrue(result.suggestions.isEmpty, "1 个月不足以代表常态，不该给数")
        XCTAssertEqual(result.needsMoreData.count, 1)
        XCTAssertEqual(result.needsMoreData.first?.categoryName, "日用")
        XCTAssertEqual(result.needsMoreData.first?.activeMonths, 1)
        XCTAssertNotNil(result.note, "要说清为什么没给")
        XCTAssertTrue(result.note!.contains("再看"), result.note!)
    }

    /// 完全没有记录 → 空建议、无 note（不制造焦虑，也不编）。
    func testNoHistoryProducesNothing() {
        let result = plan([], categories: [category("餐饮")])
        XCTAssertTrue(result.suggestions.isEmpty)
        XCTAssertTrue(result.needsMoreData.isEmpty)
        XCTAssertNil(result.note)
    }

    /// **当月不计入窗口**（当月没过完，拿它比较会得出偏低结论）。
    func testCurrentMonthIsExcluded() {
        let dining = category("餐饮")
        let result = plan([
            expense(10_000, at(2026, 7, 5), category: dining.id),
            expense(10_000, at(2026, 8, 5), category: dining.id),
            expense(1_000, at(2026, 10, 3), category: dining.id),   // 当月
        ], categories: [dining])
        // 只有 7、8 月有消费 → 中位数 10000 → 取整 10000
        XCTAssertEqual(result.suggestions.first?.suggestedMinor, 10_000)
    }

    // MARK: 算得对

    /// 稳定支出 → 中位数，并取整到人能记住的档（¥10 的倍数）。
    func testStableSpendingUsesMedianAndHumanRounding() {
        let dining = category("餐饮")
        let result = plan([
            expense(12_340, at(2026, 7, 5), category: dining.id),
            expense(12_990, at(2026, 8, 5), category: dining.id),
            expense(12_500, at(2026, 9, 5), category: dining.id),
        ], categories: [dining])
        let suggestion = result.suggestions.first
        XCTAssertNotNil(suggestion)
        // 中位数 12500 → 按 10 元档**向下**取整 = 12000
        // （取整是刻意的：用户面对 ¥125.00 这种上限只会觉得是机器算的，¥120 才记得住、能执行）
        XCTAssertEqual(suggestion?.suggestedMinor, 12_000)
    }

    /// **一次离群大额不该抬高之后每个月的额度**（这是选"中位数"而非"平均"的原因）。
    func testOutlierDoesNotInflateTheSuggestion() {
        let shopping = category("购物")
        let result = plan([
            expense(5_000, at(2026, 7, 5), category: shopping.id),
            expense(5_000, at(2026, 8, 5), category: shopping.id),
            expense(500_000, at(2026, 9, 5), category: shopping.id),   // 一台电脑
        ], categories: [shopping])
        // 平均会是 170000；中位数 5000 → 取整 5000
        XCTAssertEqual(result.suggestions.first?.suggestedMinor, 5_000,
                       "中位数应当忽略这一次大额采购")
    }

    /// 退款要**抵扣**（否则退货多的分类额度会被算高）。
    func testRefundsReduceTheSuggestion() {
        let shopping = category("购物")
        let result = plan([
            expense(20_000, at(2026, 7, 5), category: shopping.id),
            expense(20_000, at(2026, 8, 5), category: shopping.id),
            expense(20_000, at(2026, 9, 5), category: shopping.id),
            expense(6_000, at(2026, 8, 20), category: shopping.id, type: .refund),
            expense(6_000, at(2026, 9, 20), category: shopping.id, type: .refund),
        ], categories: [shopping])
        // 月度净额：20000 / 14000 / 14000 → 中位数 14000
        XCTAssertEqual(result.suggestions.first?.suggestedMinor, 14_000)
    }

    /// 收入与转账**不计入**支出预算。
    func testIncomeAndTransferAreExcluded() {
        let dining = category("餐饮")
        let result = plan([
            expense(10_000, at(2026, 8, 5), category: dining.id),
            expense(10_000, at(2026, 9, 5), category: dining.id),
            expense(900_000, at(2026, 9, 6), category: dining.id, type: .income),
            expense(900_000, at(2026, 9, 7), category: dining.id, type: .transfer),
        ], categories: [dining])
        XCTAssertEqual(result.suggestions.first?.suggestedMinor, 10_000)
    }

    /// 置信度随活跃月份增长（让用户知道这个数有多可靠）。
    func testConfidenceGrowsWithActiveMonths() {
        let dining = category("餐饮")
        let two = plan([
            expense(10_000, at(2026, 8, 5), category: dining.id),
            expense(10_000, at(2026, 9, 5), category: dining.id),
        ], categories: [dining])
        let three = plan([
            expense(10_000, at(2026, 7, 5), category: dining.id),
            expense(10_000, at(2026, 8, 5), category: dining.id),
            expense(10_000, at(2026, 9, 5), category: dining.id),
        ], categories: [dining])
        XCTAssertLessThan(two.suggestions.first!.confidence, three.suggestions.first!.confidence)
        XCTAssertLessThanOrEqual(three.suggestions.first!.confidence, 0.95, "置信度不该声称 100%")
    }

    /// 每条建议都要能解释依据。
    func testEverySuggestionExplainsItsBasis() {
        let dining = category("餐饮")
        let result = plan([
            expense(10_000, at(2026, 8, 5), category: dining.id),
            expense(10_000, at(2026, 9, 5), category: dining.id),
        ], categories: [dining])
        let text = result.suggestions.first!.explanation
        XCTAssertTrue(text.contains("中位"), text)
        XCTAssertTrue(text.contains("2 个月"), text)
    }

    // MARK: 目标与收入

    /// **建议合计不得超过「收入 − 目标月供」**——超了就整体下调并说明原因。
    ///
    /// 这是"结合目标"的关键一环：目标月供是必须先留出来的钱。
    func testGoalCommitmentCapsTheTotalAndExplainsWhy() {
        let dining = category("餐饮")
        let shopping = category("购物")
        // 收入 10000 元/月（30 天间隔），目标需每月存 7000 元 → 可用 3000 元
        let income = IncomeModel(
            medianAmountMinor: 1_000_000, currency: .cny, medianIntervalDays: 30,
            reliability: .salary, occurrences: 6, nextExpectedAt: now,
            expectedLowMinor: 900_000, expectedHighMinor: 1_100_000
        )
        let goal = GoalDefinition(
            name: "买房首付", targetMinor: 2_900_000, currency: .cny,
            deadline: calendar.date(byAdding: .month, value: 3, to: now), createdAt: now
        )
        let result = plan([
            expense(60_000, at(2026, 7, 5), category: dining.id),
            expense(60_000, at(2026, 8, 5), category: dining.id),
            expense(60_000, at(2026, 9, 5), category: dining.id),
            expense(50_000, at(2026, 7, 6), category: shopping.id),
            expense(50_000, at(2026, 8, 6), category: shopping.id),
            expense(50_000, at(2026, 9, 6), category: shopping.id),
        ], categories: [dining, shopping], goals: [goal], income: income)

        // 收入 10000 元/月 − 目标月供约 9457 元 = 可用约 543 元；
        // 而按消费算出的建议合计 1100 元 → 必须整体下调（否则预算总和根本不可能达成）
        XCTAssertTrue(result.scaledBecauseOfCap, "建议合计应超过可用额度并被收紧")
        XCTAssertLessThanOrEqual(result.totalSuggestedMinor, result.availableMinor ?? 0,
                                 "建议合计不得超过可用额度")
        XCTAssertNotNil(result.note)
        XCTAssertTrue(result.note!.contains("目标月供"), result.note!)
        XCTAssertGreaterThan(result.goalCommitmentMinor, 0)
    }

    /// **收入未知时不做上限**（不编一个收入出来）。
    func testUnknownIncomeMeansNoCap() {
        let dining = category("餐饮")
        let result = plan([
            expense(10_000, at(2026, 8, 5), category: dining.id),
            expense(10_000, at(2026, 9, 5), category: dining.id),
        ], categories: [dining])
        XCTAssertNil(result.availableMinor, "不知道收入就不该假装知道上限")
        XCTAssertFalse(result.scaledBecauseOfCap)
        XCTAssertEqual(result.totalSuggestedMinor, 10_000)
    }

    /// 没有目标时：可用额度 = 收入，不受目标影响。
    func testNoGoalsMeansFullIncomeIsAvailable() {
        let dining = category("餐饮")
        let income = IncomeModel(
            medianAmountMinor: 1_000_000, currency: .cny, medianIntervalDays: 30,
            reliability: .salary, occurrences: 6, nextExpectedAt: now,
            expectedLowMinor: 900_000, expectedHighMinor: 1_100_000
        )
        let result = plan([
            expense(10_000, at(2026, 8, 5), category: dining.id),
            expense(10_000, at(2026, 9, 5), category: dining.id),
        ], categories: [dining], income: income)
        XCTAssertEqual(result.goalCommitmentMinor, 0)
        XCTAssertEqual(result.availableMinor, 1_000_000)
        XCTAssertFalse(result.scaledBecauseOfCap)
    }

    /// 币种不符的支出不计入（避免把外币金额当本币）。
    func testOtherCurrencyIsExcluded() {
        let dining = category("餐饮")
        var usd = expense(10_000, at(2026, 8, 5), category: dining.id)
        usd = Transaction(
            id: usd.id, accountID: usd.accountID, type: .expense,
            amount: Money(unchecked: 10_000, currency: .usd),
            occurredAt: usd.occurredAt, categoryID: dining.id, source: .manual
        )
        let result = plan([
            usd,
            expense(10_000, at(2026, 9, 5), category: dining.id),
        ], categories: [dining])
        XCTAssertTrue(result.suggestions.isEmpty, "外币支出不该参与本币预算建议")
    }

    // MARK: 取整

    /// 小额按 10 元档、大额按 50 元档，且**向下取整**（不越过可用额度）。
    func testHumanRoundingIsDownward() {
        XCTAssertEqual(BudgetSuggestionEngine.humanRounding(forMinor: 12_346), 12_000)
        XCTAssertEqual(BudgetSuggestionEngine.humanRounding(forMinor: 9_999), 9_000)
        XCTAssertEqual(BudgetSuggestionEngine.humanRounding(forMinor: 123_456), 120_000)
        XCTAssertLessThanOrEqual(BudgetSuggestionEngine.humanRounding(forMinor: 123_456), 123_456)
    }
}
