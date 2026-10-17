import XCTest
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangProduct
@testable import YuzhangFinance

/// **对抗性 TDD · 第 1 轮**：本轮新引擎的边界与退化输入。
///
/// 这些引擎都是"给用户建议/提醒"的，错误方式不是崩溃而是**说出一个错的数**。
/// 所以重点攻：空数据、负净额、除零、边界值、极端参数。
final class NewEngineEdgeCaseTests: XCTestCase {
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
    private func expense(_ minor: Int64, _ when: Date, category: CategoryID?,
                         type: TransactionType = .expense, currency: CurrencyCode = .cny) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: currency),
            occurredAt: when, categoryID: category, source: .manual
        )
    }

    // MARK: BudgetSuggestionEngine

    /// **只有退款的分类净额为负** → 不该给出 0 或负数额度建议。
    func testCategoryWithOnlyRefundsIsNotSuggested() {
        let shopping = category("购物")
        let result = BudgetSuggestionEngine.plan(
            transactions: [
                expense(5_000, date(2026, 8, 5), category: shopping.id, type: .refund),
                expense(5_000, date(2026, 9, 5), category: shopping.id, type: .refund),
            ],
            categories: [shopping], goals: [], incomeModel: nil,
            now: date(2026, 10, 14), calendar: calendar, currency: .cny
        )
        for suggestion in result.suggestions {
            XCTAssertGreaterThan(suggestion.suggestedMinor, 0, "额度建议必须是正数")
        }
        XCTAssertTrue(result.suggestions.isEmpty, "净额为负的分类不该有额度建议：\(result.suggestions.count)")
    }

    /// **目标已过期**（deadline 在过去）→ 不该算出巨额月供把额度压到 0。
    func testPastDeadlineGoalDoesNotZeroOutBudgets() {
        let dining = category("餐饮")
        let goal = GoalDefinition(
            name: "旧目标", targetMinor: 10_000_000, currency: .cny,
            deadline: date(2025, 1, 1), createdAt: date(2024, 1, 1)
        )
        let income = IncomeModel(
            medianAmountMinor: 1_000_000, currency: .cny, medianIntervalDays: 30,
            reliability: .salary, occurrences: 6, nextExpectedAt: date(2026, 10, 1),
            expectedLowMinor: 900_000, expectedHighMinor: 1_100_000
        )
        let result = BudgetSuggestionEngine.plan(
            transactions: [
                expense(10_000, date(2026, 8, 5), category: dining.id),
                expense(10_000, date(2026, 9, 5), category: dining.id),
            ],
            categories: [dining], goals: [goal], incomeModel: income,
            now: date(2026, 10, 14), calendar: calendar, currency: .cny
        )
        XCTAssertGreaterThan(result.availableMinor ?? 0, 0,
                             "过期目标不该让可用额度变成 0（否则所有建议都被抹掉）")
    }

    /// 收入极低（< 目标月供）→ 可用额度为 0，建议被清空但**必须解释**。
    func testIncomeBelowGoalCommitmentExplains() {
        let dining = category("餐饮")
        let goal = GoalDefinition(
            name: "大目标", targetMinor: 100_000_000, currency: .cny,
            deadline: calendar.date(byAdding: .month, value: 2, to: date(2026, 10, 14)),
            createdAt: date(2026, 1, 1)
        )
        let income = IncomeModel(
            medianAmountMinor: 500_000, currency: .cny, medianIntervalDays: 30,
            reliability: .salary, occurrences: 6, nextExpectedAt: date(2026, 10, 1),
            expectedLowMinor: 400_000, expectedHighMinor: 600_000
        )
        let result = BudgetSuggestionEngine.plan(
            transactions: [
                expense(10_000, date(2026, 8, 5), category: dining.id),
                expense(10_000, date(2026, 9, 5), category: dining.id),
            ],
            categories: [dining], goals: [goal], incomeModel: income,
            now: date(2026, 10, 14), calendar: calendar, currency: .cny
        )
        XCTAssertEqual(result.availableMinor, 0)
        XCTAssertNotNil(result.note, "可用额度为 0 时必须解释，不能让用户以为建议丢了")
    }

    /// 建议额度**必须向下取整**到档位（不能因为取整而超出可用额度）。
    func testRoundingNeverExceedsAvailable() {
        XCTAssertEqual(BudgetSuggestionEngine.humanRounding(forMinor: 1_999), 1_000)
        XCTAssertEqual(BudgetSuggestionEngine.humanRounding(forMinor: 999), 0)
        XCTAssertEqual(BudgetSuggestionEngine.humanRounding(forMinor: 0), 0)
    }

    /// `humanRounding` 对负数不该产生荒谬结果（防御性）。
    func testHumanRoundingWithNegativeInput() {
        let rounded = BudgetSuggestionEngine.humanRounding(forMinor: -1_500)
        XCTAssertLessThanOrEqual(rounded, 0, "负数输入不该变成正数")
    }

    // MARK: ProactiveNudgeEngine

    /// 垫款正好 30 天 → 应当提示（边界包含）。
    func testStaleReimbursementExactBoundary() {
        let now = date(2026, 9, 30)
        let exactly30 = calendar.date(byAdding: .day, value: -30, to: now)!
        var purchase = expense(149_800, exactly30, category: CategoryID())
        purchase = Transaction(
            id: purchase.id, accountID: purchase.accountID, type: .expense,
            amount: purchase.amount, occurredAt: purchase.occurredAt,
            categoryID: purchase.categoryID, source: .manual, reimbursement: .pending
        )
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [purchase], categories: [], budgetStatuses: [],
            now: now, calendar: calendar, currency: .cny
        )
        XCTAssertNotNil(nudges.first { $0.kind == .staleReimbursement },
                        "正好 30 天应当提示（边界包含）")
    }

    /// 已报销/已放弃的**不该**被提示"该报了"。
    func testNonOutstandingReimbursementsAreNotNudged() {
        let old = calendar.date(byAdding: .day, value: -60, to: date(2026, 9, 30))!
        let received = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 100_000, currency: .cny),
            occurredAt: old, categoryID: CategoryID(), source: .manual,
            reimbursement: .received
        )
        let writtenOff = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 50_000, currency: .cny),
            occurredAt: old, categoryID: CategoryID(), source: .manual,
            reimbursement: .writtenOff
        )
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [received, writtenOff], categories: [], budgetStatuses: [],
            now: date(2026, 9, 30), calendar: calendar, currency: .cny
        )
        XCTAssertTrue(nudges.isEmpty, "已报/已放弃的垫款不该再提醒")
    }

    /// `maxNudges = 0` → 不返回任何（尊重调用方配置）。
    func testZeroMaxNudgesReturnsNothing() {
        let dining = category("外卖")
        var thresholds = ProactiveNudgeEngine.Thresholds()
        thresholds.maxNudges = 0
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 8, 10), category: dining.id),
                expense(500_000, date(2026, 9, 10), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny, thresholds: thresholds
        )
        XCTAssertTrue(nudges.isEmpty)
    }

    /// 预算 spent = 0 → 不该报（还没花就报警是噪音）。
    ///
    /// 说明：这是**防御性**检查——`BudgetEngine` 正常不会产出"零支出+高预测"这种不一致输入，
    /// 但预测口径以后会改，引擎不该依赖上游永远正确。
    func testZeroSpentBudgetDoesNotNudge() {
        let status = CategoryBudgetStatus(
            categoryName: "餐饮", categoryID: CategoryID(),
            budgetMinor: 100_000, spentMinor: 0, pace: .onTrack,
            projectedMonthEndMinor: 200_000, suggestedDailyRemainingMinor: 5_000,
            monthProgressPercent: 0.1
        )
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [], categories: [], budgetStatuses: [status],
            now: date(2026, 9, 5), calendar: calendar, currency: .cny
        )
        XCTAssertTrue(nudges.first { $0.kind == .budgetRunningOut } == nil,
                      "一分钱都还没花，不该提示'撑不到月底'")
    }

    /// 两个不同分类的环比提醒 **id 不能相同**（否则去重会把它们当成同一条）。
    func testNudgeIDsAreDistinctPerCategory() {
        let a = category("外卖"), b = category("打车")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 8, 10), category: a.id),
                expense(300_000, date(2026, 9, 10), category: a.id),
                expense(100_000, date(2026, 8, 11), category: b.id),
                expense(300_000, date(2026, 9, 11), category: b.id),
            ],
            categories: [a, b], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny,
            thresholds: { var t = ProactiveNudgeEngine.Thresholds(); t.maxNudges = 5; return t }()
        )
        let ids = nudges.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count, "不同分类的提醒 id 必须不同：\(ids)")
    }

    // MARK: RecordOrchestration

    /// 空队列批量确认 → 0 失败，不崩。
    @MainActor
    func testConfirmAllOnEmptyQueue() async {
        final class EmptyHost: RecordOrchestrationHost {
            var pendingDrafts: [RecordFlow.PendingDraft] = []
            func makeDraft(from text: String) async throws -> TransactionDraft { TransactionDraft() }
            func record(_ draft: TransactionDraft, raw: String, source: TransactionSource,
                        receiptPath: String?, beneficiary: FinancialAPI.BeneficiaryOverride)
                async throws -> Transaction {
                XCTFail("空队列不该记账")
                throw RecordPipelineError.notReady
            }
            func apply(_ effect: PendingSideEffect, entry: RecordFlow.PendingDraft) async {}
            func beneficiaryName(in text: String) -> String? { nil }
            func beneficiaryTagID(named name: String) -> BeneficiaryTagID? { nil }
            func notice(_ text: String, isError: Bool) {}
            func refreshAfterChange() async {}
        }
        let failed = await RecordOrchestration.confirmAll(in: EmptyHost())
        XCTAssertEqual(failed, 0)
    }

    // MARK: ReceiptDateResolution

    /// 闰年 2 月 29 日能采纳；不存在的 2 月 30 日不采纳。
    func testLeapDayHandling() {
        let now = date(2028, 3, 15)
        XCTAssertNotNil(ReceiptDateResolution.resolve(dateISO: "2028-02-29", now: now, calendar: calendar))
        XCTAssertNil(ReceiptDateResolution.resolve(dateISO: "2026-02-30", now: now, calendar: calendar))
    }

    /// 带时区偏移的 ISO8601 也要能解析（不能被时区搞成前一天）。
    func testISO8601WithOffset() {
        let now = date(2026, 10, 14)
        let resolved = ReceiptDateResolution.resolve(
            dateISO: "2026-10-13T08:00:00+08:00", now: now, calendar: calendar
        )
        XCTAssertNotNil(resolved)
        XCTAssertEqual(calendar.component(.day, from: resolved!), 13)
    }

    // MARK: YuanConversion

    /// 负零、极小值、正好上限。
    func testYuanConversionBoundaries() {
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: -0.0), 0)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 0.004), 0)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 0.005), 1)
        XCTAssertNotNil(YuanConversion.minorUnits(fromYuan: 1_000_000_000_000))
        XCTAssertNil(YuanConversion.minorUnits(fromYuan: 1_000_000_000_001))
    }
}
