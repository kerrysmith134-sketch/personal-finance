import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData
@testable import YuzhangProduct

/// **对抗性 TDD · 第 5 轮**：学习闭环 + 提醒算术精确性。
///
/// 这两处错都会"看起来对"：学习没生效只是"它还是不学"，
/// 算术差一点只是"百分比差几个点"——用户很难发现，但会破坏信任。
final class LearningAndArithmeticTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 12))!
    }

    // MARK: 学习：改类型后仍要学习分类

    /// 把一笔支出改成退款后，**分类纠正仍然要被学到**（不能因为改了类型就断掉学习链）。
    func testCategoryLearningStillWorksAfterTypeChange() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        let base = date(2026, 10, 14)
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(base), timeZone: calendar.timeZone
        )
        let draft = try await pipeline.draft(from: "青桔折叠滑板车 3")
        let recorded = try await pipeline.confirm(draft, rawInput: "青桔折叠滑板车 3", source: .text)

        let target = try await store.ensureCategory(named: "母婴")
        let account = try await store.fetchAccounts()[0]
        // 改成退款（类型变了），同时把分类改对
        _ = try await store.amend(
            transactionID: recorded.id,
            to: TransactionAmendment(
                type: .refund, amountMinor: 300, currency: .cny,
                accountID: account.id, categoryID: target.id,
                occurredAt: base, note: nil
            ),
            reason: "改类型并改分类", clock: FixedClock(base)
        )

        let learned = try await store.fetchLearnedClassKeywords()
        XCTAssertTrue(learned.contains { $0.keyword == "青桔折叠滑板车" && $0.category == "母婴" },
                      "改类型的同时纠正分类，学习必须仍然生效：\(learned.prefix(5))")
    }

    // MARK: 提醒算术

    /// 提醒里的百分比必须等于 (本月-上月)/上月，不能四舍五入到失真。
    func testSpikePercentMatchesExactArithmetic() {
        var cal = calendar
        cal.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        let category = CategoryRecord(id: CategoryID(), name: "外卖", kind: .expense)
        // 上月同期 1000 元，本月 1500 元 → 正好 50%
        let transactions = [
            Transaction(id: TransactionID(), accountID: AccountID(), type: .expense,
                        amount: Money(unchecked: 100_000, currency: .cny),
                        occurredAt: date(2026, 8, 10), categoryID: category.id, source: .manual),
            Transaction(id: TransactionID(), accountID: AccountID(), type: .expense,
                        amount: Money(unchecked: 150_000, currency: .cny),
                        occurredAt: date(2026, 9, 10), categoryID: category.id, source: .manual),
        ]
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: transactions, categories: [category], budgetStatuses: [],
            now: date(2026, 9, 30), calendar: cal, currency: .cny
        )
        guard let spike = nudges.first(where: { $0.kind == .categorySpike }) else {
            return XCTFail("应当有环比提醒")
        }
        XCTAssertTrue(spike.headline.contains("50%"), "1500 vs 1000 正好是 +50%：\(spike.headline)")
        XCTAssertTrue(spike.detail.contains("1,500"), spike.detail)
        XCTAssertTrue(spike.detail.contains("1,000"), spike.detail)
    }

    /// 上月为 0（新增支出）时不能报出"∞%"或"NaN%"。
    func testNewSpendingWithoutBaselineDoesNotProduceGarbagePercent() {
        let category = CategoryRecord(id: CategoryID(), name: "新爱好", kind: .expense)
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                Transaction(id: TransactionID(), accountID: AccountID(), type: .expense,
                            amount: Money(unchecked: 50_000, currency: .cny),
                            occurredAt: date(2026, 9, 10), categoryID: category.id, source: .manual),
            ],
            categories: [category], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny
        )
        for nudge in nudges {
            XCTAssertFalse(nudge.headline.contains("inf"), nudge.headline)
            XCTAssertFalse(nudge.headline.contains("nan"), nudge.headline)
            XCTAssertFalse(nudge.headline.lowercased().contains("inf"), nudge.headline)
        }
    }

    // MARK: 采纳建议后额度状态要跟上

    /// 采纳建议 → 写入额度 → `BudgetEngine` 的状态必须反映出来（否则界面还是"未设预算"）。
    func testAdoptingSuggestionShowsUpInBudgetStatuses() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        let categories = try await store.fetchCategories()
        guard let dining = categories.first(where: { $0.name == "餐饮" }) else {
            return XCTFail("缺少餐饮分类")
        }
        for month in [8, 9] {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("b-\(month)"), type: .expense,
                amount: Money(unchecked: 30_000, currency: .cny), accountID: account.id,
                occurredAt: date(2026, month, 5), categoryID: dining.id, source: .manual
            ))
        }
        let transactions = try await store.fetchTransactions()
        let plan = BudgetSuggestionEngine.plan(
            transactions: transactions, categories: categories, goals: [],
            incomeModel: nil, now: date(2026, 10, 14), calendar: calendar, currency: .cny
        )
        guard let suggestion = plan.suggestions.first else { return XCTFail("应当有建议") }
        try await store.setCategoryBudget(categoryID: suggestion.categoryID, monthlyMinor: suggestion.suggestedMinor)

        let budgets = try await store.fetchCategoryBudgets()
        let statuses = BudgetEngine.statuses(
            transactions: transactions, categories: categories, budgets: budgets,
            reference: date(2026, 10, 14), currency: .cny, calendar: calendar
        )
        XCTAssertTrue(statuses.contains { $0.categoryID == suggestion.categoryID },
                      "采纳后额度状态里必须出现该分类（否则界面仍显示'未设预算'）")
    }
}
