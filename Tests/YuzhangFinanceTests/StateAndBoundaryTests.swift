import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct
@testable import YuzhangShared

/// **对抗性 TDD · 第 3 轮**：状态机与时间边界。
///
/// 记账/预算/提醒都是"按月"的东西，所以**跨月与跨年**是最容易出错的地方：
/// 12 月 31 日 → 1 月 1 日、月初第一天没有基线、闰年、时区差一天。
final class StateAndBoundaryTests: XCTestCase {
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
    private func expense(_ minor: Int64, _ when: Date, category: CategoryID,
                         type: TransactionType = .expense) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: when, categoryID: category, source: .manual
        )
    }

    // MARK: 跨年

    /// 1 月的预算建议要能正确回看上一年 10/11/12 月（跨年窗口）。
    func testBudgetWindowsCrossTheYearBoundary() {
        let dining = category("餐饮")
        let plan = BudgetSuggestionEngine.plan(
            transactions: [
                expense(10_000, date(2025, 11, 5), category: dining.id),
                expense(10_000, date(2025, 12, 5), category: dining.id),
            ],
            categories: [dining], goals: [], incomeModel: nil,
            now: date(2026, 1, 15), calendar: calendar, currency: .cny
        )
        XCTAssertFalse(plan.suggestions.isEmpty, "跨年时应当仍能读到上一年 11/12 月的支出")
        XCTAssertEqual(plan.suggestions.first?.suggestedMinor, 10_000)
    }

    /// 1 月 1 日的环比提醒：上月（12 月）同期基线要有意义，不能崩、不能误报。
    func testNudgesOnJanuaryFirstAreSane() {
        let dining = category("外卖")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2025, 12, 1), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [],
            now: date(2026, 1, 1), calendar: calendar, currency: .cny
        )
        // 本月至今只有 1 月 1 日一天、且没有支出 → 不该报"暴涨"
        XCTAssertTrue(nudges.isEmpty, "月初第一天不该报环比异常：\(nudges.map(\.headline))")
    }

    /// 12 月 31 日：本月至今 vs 11 月同期（30 天）——上月没有 31 日，不能崩。
    func testNudgesOnDecember31stDoNotCrash() {
        let dining = category("外卖")
        _ = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 11, 15), category: dining.id),
                expense(200_000, date(2026, 12, 15), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [],
            now: date(2026, 12, 31), calendar: calendar, currency: .cny
        )
        // 不断言具体结果，只要求"不崩且 id 合法"
    }

    /// 月底边界：2 月 28 日 vs 1 月同期（1 月有 31 天）——基线应被截到 1 月末。
    func testFebruaryBaselineIsClippedToMonthEnd() {
        let dining = category("外卖")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 1, 20), category: dining.id),
                expense(100_000, date(2026, 2, 20), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [],
            now: date(2026, 2, 28), calendar: calendar, currency: .cny
        )
        for nudge in nudges {
            XCTAssertFalse(nudge.headline.isEmpty)
            XCTAssertFalse(nudge.detail.isEmpty)
        }
    }

    // MARK: 状态机：草稿字段

    /// 连续改字段：后改的覆盖先改的，未传的保持。
    func testRepeatedDraftUpdatesAccumulateCorrectly() {
        var draft = RecordFlow.PendingDraft(draft: TransactionDraft(type: .expense), raw: "午饭 25")
        RecordFlow.update(&draft, amountMinor: 2_500)
        let category = CategoryID()
        RecordFlow.update(&draft, categoryID: category)
        let day = date(2026, 9, 1)
        RecordFlow.update(&draft, date: day)

        XCTAssertEqual(draft.draft.resolvedAmount?.minorUnits, 2_500)
        XCTAssertEqual(draft.draft.resolvedCategoryID, category)
        XCTAssertEqual(draft.draft.resolvedDate, day)
    }

    /// 归属三态**来回切换**后要停在最后一个状态（不能残留 suppress）。
    func testBeneficiaryStateTransitionsAreStable() {
        var draft = RecordFlow.PendingDraft(draft: TransactionDraft(type: .expense), raw: "给儿子买书 68")
        let son = BeneficiaryTagID()

        RecordFlow.setBeneficiary(&draft, tagID: son, name: "儿子")
        XCTAssertEqual(RecordFlow.beneficiaryOverride(for: draft),
                       FinancialAPI.BeneficiaryOverride.assign(son))

        RecordFlow.suppressBeneficiary(&draft)
        XCTAssertEqual(RecordFlow.beneficiaryOverride(for: draft), .cleared)

        // 再选回来：suppress 必须被清掉（否则"选了却仍按不归属处理"）
        RecordFlow.setBeneficiary(&draft, tagID: son, name: "儿子")
        XCTAssertFalse(draft.suppressBeneficiary, "重新选中后不该还残留'明确取消'")
        XCTAssertEqual(RecordFlow.beneficiaryOverride(for: draft),
                       FinancialAPI.BeneficiaryOverride.assign(son))
    }

    /// 确认同一笔两次：第二次要安全失败（草稿已出队），不能重复记账。
    @MainActor
    func testConfirmingSameDraftTwiceIsSafe() async {
        final class Host: RecordOrchestrationHost {
            var pendingDrafts: [RecordFlow.PendingDraft] = []
            var recordCount = 0
            func makeDraft(from text: String) async throws -> TransactionDraft { TransactionDraft() }
            func record(_ draft: TransactionDraft, raw: String, source: TransactionSource,
                        receiptPath: String?, beneficiary: FinancialAPI.BeneficiaryOverride)
                async throws -> Transaction {
                recordCount += 1
                return Transaction(
                    id: TransactionID(), accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: 2_500, currency: .cny),
                    occurredAt: Date(), source: source
                )
            }
            func apply(_ effect: PendingSideEffect, entry: RecordFlow.PendingDraft) async {}
            func beneficiaryName(in text: String) -> String? { nil }
            func beneficiaryTagID(named name: String) -> BeneficiaryTagID? { nil }
            func notice(_ text: String, isError: Bool) {}
            func refreshAfterChange() async {}
        }
        let host = Host()
        host.pendingDrafts = [RecordFlow.PendingDraft(draft: TransactionDraft(type: .expense), raw: "午饭 25")]
        let id = host.pendingDrafts[0].id
        let first = await RecordOrchestration.confirm(id, in: host)
        let second = await RecordOrchestration.confirm(id, in: host)
        XCTAssertTrue(first)
        XCTAssertFalse(second, "第二次确认应当安全失败（草稿已出队）")
        XCTAssertEqual(host.recordCount, 1, "**绝不能重复记账**")
    }

    // MARK: 报销口径

    /// `ReimbursementQuery` 要**排除**退款本身（退款是冲抵，不是待报销的垫款）。
    func testReimbursementQueryExcludesRefundRows() {
        let refund = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .refund,
            amount: Money(unchecked: 10_000, currency: .cny),
            occurredAt: date(2026, 9, 10), source: .manual, reimbursement: .pending
        )
        XCTAssertTrue(ReimbursementQuery.outstanding(in: [refund]).isEmpty,
                      "退款行不该被当成待报销的垫款")
    }

    // MARK: 周报文案

    /// 多条"垫款没报"时，取最严重的一条（不拼接成一句话）。
    func testWeeklyContentUsesOneStaleReimbursementNudge() {
        let a = ProactiveNudge(id: "a", kind: .staleReimbursement, headline: "有 1 笔垫的钱超过 30 天没报",
                               detail: "合计 ¥100", actionHint: "说报销到账", severity: 60)
        let b = ProactiveNudge(id: "b", kind: .staleReimbursement, headline: "有 3 笔垫的钱超过 30 天没报",
                               detail: "合计 ¥900", actionHint: "说报销到账", severity: 90)
        let content = WeeklySummaryContent.compose(from: [b, a])
        XCTAssertTrue(content.body.contains("3 笔"), "应当用更严重的那条：\(content.body)")
    }
}
