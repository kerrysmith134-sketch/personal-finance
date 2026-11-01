import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct
@testable import YuzhangShared

/// **对抗性 TDD · 第 4 轮**：退化数学与真实世界的脏输入。
///
/// 前三轮抓到的都是"边界没守住"。这一轮专攻**退化情形**：
/// 可用额度只剩 1 分、通知文案过长、金额字符串带符号/空格/全角。
final class DegenerateInputTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }
    private func category(_ name: String) -> CategoryRecord {
        CategoryRecord(id: CategoryID(), name: name, kind: .expense)
    }
    private func expense(_ minor: Int64, _ when: Date, category: CategoryID) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: when, categoryID: category, source: .manual
        )
    }

    // MARK: 预算：可用额度退化

    /// 可用额度极小（1 分）→ 建议被抹成 0，但**不能出现负数**，且要解释。
    func testTinyAvailableBudgetDegeneratesSafely() {
        let dining = category("餐饮")
        // 收入 10000 元，目标把可用压到 1 分
        let income = IncomeModel(
            medianAmountMinor: 1_000_000, currency: .cny, medianIntervalDays: 30,
            reliability: .salary, occurrences: 6, nextExpectedAt: date(2026, 10, 1),
            expectedLowMinor: 900_000, expectedHighMinor: 1_100_000
        )
        let goal = GoalDefinition(
            name: "极限目标", targetMinor: 1_000_000 - 1, currency: .cny,
            deadline: calendar.date(byAdding: .month, value: 1, to: date(2026, 10, 14)),
            createdAt: date(2026, 1, 1)
        )
        let plan = BudgetSuggestionEngine.plan(
            transactions: [
                expense(30_000, date(2026, 8, 5), category: dining.id),
                expense(30_000, date(2026, 9, 5), category: dining.id),
            ],
            categories: [dining], goals: [goal], incomeModel: income,
            now: date(2026, 10, 14), calendar: calendar, currency: .cny
        )
        for suggestion in plan.suggestions {
            XCTAssertGreaterThanOrEqual(suggestion.suggestedMinor, 0, "额度不能为负")
        }
        XCTAssertGreaterThanOrEqual(plan.totalSuggestedMinor, 0)
        if plan.suggestions.isEmpty {
            XCTAssertNotNil(plan.note, "建议被压缩到 0 时必须解释，不能让用户以为功能坏了")
        }
    }

    /// 收紧后的合计**绝不超过**可用额度（这是"预算总和可达"的底线）。
    func testScaledTotalNeverExceedsAvailable() {
        var categories: [CategoryRecord] = []
        var transactions: [Transaction] = []
        for index in 0..<4 {
            let c = category("分类\(index)")
            categories.append(c)
            transactions.append(expense(50_000, date(2026, 8, 5), category: c.id))
            transactions.append(expense(50_000, date(2026, 9, 5), category: c.id))
        }
        let income = IncomeModel(
            medianAmountMinor: 300_000, currency: .cny, medianIntervalDays: 30,
            reliability: .salary, occurrences: 6, nextExpectedAt: date(2026, 10, 1),
            expectedLowMinor: 250_000, expectedHighMinor: 350_000
        )
        let plan = BudgetSuggestionEngine.plan(
            transactions: transactions, categories: categories, goals: [],
            incomeModel: income, now: date(2026, 10, 14), calendar: calendar, currency: .cny
        )
        if let available = plan.availableMinor {
            XCTAssertLessThanOrEqual(plan.totalSuggestedMinor, available,
                                     "收紧后合计不得超过可用额度（否则预算不可能达成）")
        }
        XCTAssertEqual(plan.totalSuggestedMinor, plan.suggestions.reduce(0) { $0 + $1.suggestedMinor })
    }

    // MARK: 通知文案长度

    /// 通知正文过长会被系统截断——必须保持短到能读完。
    func testWeeklyNotificationBodyIsShort() {
        let long = ProactiveNudge(
            id: "x", kind: .staleReimbursement,
            headline: String(repeating: "有垫款还没报", count: 10),
            detail: "", actionHint: "", severity: 50
        )
        let content = WeeklySummaryContent.compose(from: [long])
        XCTAssertLessThan(content.body.count, 120, "通知正文应当短到能在锁屏读完：\(content.body.count) 字")
    }

    // MARK: 金额串的脏输入

    /// 真实输入里会出现全角符号、空格、货币符号。
    func testYuanParsingHandlesDirtyStrings() {
        XCTAssertEqual(YuanConversion.minorUnits(fromYuanText: "1,234.50"), 123_450)
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: "¥1,234"))
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: " 1234 "))
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: "１２３４"), "全角数字不该被当成金额")
    }

    /// 按币种精度换算（C-35）：日元输入 500 就是 500 个最小单位，不能 ×100。
    func testMinorUnitsRespectCurrencyScale() {
        XCTAssertEqual(YuanConversion.minorUnits(fromText: "500", scale: 0), 500)
        XCTAssertEqual(YuanConversion.minorUnits(fromText: "1,500", scale: 0), 1_500)
        XCTAssertEqual(YuanConversion.minorUnits(fromText: "12.34", scale: 2), 1_234)
        XCTAssertEqual(YuanConversion.minorUnits(fromText: "1.234", scale: 3), 1_234)
        XCTAssertNil(YuanConversion.minorUnits(fromText: "abc", scale: 0))
        XCTAssertNil(YuanConversion.minorUnits(fromValue: .infinity, scale: 0))
    }

    // MARK: 错误文案

    /// 每种记账错误都要有一句**能据此行动**的话（不能渗出枚举名）。
    func testEveryRecordErrorHasActionableCopy() {
        let errors: [RecordPipelineError] = [
            .missingAmount, .missingAccount, .accountHintNotFound("招行"),
            .missingMerchantResolution, .fxRateUnavailable(from: .usd, to: .cny), .notReady,
        ]
        for error in errors {
            let copy = RecordErrorMessage.text(for: error, input: "午饭 25")
            XCTAssertFalse(copy.isEmpty)
            XCTAssertFalse(copy.contains("RecordPipelineError"), "不能把枚举名给用户：\(copy)")
            XCTAssertFalse(copy.contains("case "), "不能把枚举名给用户：\(copy)")
        }
    }

    // MARK: 提醒：极端阈值

    /// 阈值为 0 / 负数时不该崩、也不该疯狂输出。
    func testZeroThresholdsDoNotCrash() {
        var thresholds = ProactiveNudgeEngine.Thresholds()
        thresholds.categorySpikeMinMinor = 0
        thresholds.categorySpikeMinPercent = 0
        thresholds.staleReimbursementDays = 0
        let dining = category("外卖")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(1, date(2026, 8, 10), category: dining.id),
                expense(2, date(2026, 9, 10), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny, thresholds: thresholds
        )
        XCTAssertLessThanOrEqual(nudges.count, thresholds.maxNudges)
    }
}
