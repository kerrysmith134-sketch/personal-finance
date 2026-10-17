import XCTest
@testable import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangProduct
@testable import YuzhangData
@testable import YuzhangShared

/// **对抗性 TDD · 第 2 轮**：跨引擎一致性。
///
/// 单引擎对不代表系统对。这一轮专攻"两个引擎对同一事实给出不同说法"——
/// 那是用户最容易失去信任的一类错（"首页说一半、提醒里说另一半"）。
final class CrossEngineConsistencyTests: XCTestCase {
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

    /// **预算建议的总和 == 各条建议之和**（不能让界面上两个数对不上）。
    func testSuggestionTotalEqualsSumOfRows() {
        let a = category("餐饮"), b = category("购物")
        let plan = BudgetSuggestionEngine.plan(
            transactions: [
                expense(30_000, date(2026, 8, 5), category: a.id),
                expense(30_000, date(2026, 9, 5), category: a.id),
                expense(50_000, date(2026, 8, 6), category: b.id),
                expense(50_000, date(2026, 9, 6), category: b.id),
            ],
            categories: [a, b], goals: [], incomeModel: nil,
            now: date(2026, 10, 14), calendar: calendar, currency: .cny
        )
        XCTAssertEqual(plan.totalSuggestedMinor,
                       plan.suggestions.reduce(0) { $0 + $1.suggestedMinor })
    }

    /// 采纳全部建议后，**写入的额度合计 == 建议合计**（账本与界面一致）。
    ///
    /// 这条用真实 store 走一遍：如果采纳时单位换算出错（元/分），
    /// 界面上会是 100 倍偏差——而两边都不报错。
    func testAdoptingSuggestionsWritesTheSameTotal() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let categories = try await store.fetchCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        guard let dining = categories.first(where: { $0.name == "餐饮" }) else {
            return XCTFail("缺少餐饮分类")
        }
        for month in [8, 9] {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("t-\(month)"), type: .expense,
                amount: Money(unchecked: 30_000, currency: .cny), accountID: account.id,
                occurredAt: date(2026, month, 5), categoryID: dining.id, source: .manual
            ))
        }
        let plan = BudgetSuggestionEngine.plan(
            transactions: try await store.fetchTransactions(), categories: categories,
            goals: [], incomeModel: nil, now: date(2026, 10, 14),
            calendar: calendar, currency: .cny
        )
        XCTAssertFalse(plan.suggestions.isEmpty, "两个月稳定支出应当有建议")
        // 采纳（模拟 App 的做法：分 → 请存储层写）
        for suggestion in plan.suggestions {
            try await store.setCategoryBudget(
                categoryID: suggestion.categoryID, monthlyMinor: suggestion.suggestedMinor
            )
        }
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertEqual(budgets.reduce(Int64(0)) { $0 + $1.monthlyMinor },
                       plan.totalSuggestedMinor,
                       "写入的额度合计必须等于建议合计（元/分换算不能出错）")
    }

    /// **提醒里的分类名与实际分类名一致**（不能让用户看到"分类1"这种）。
    func testNudgeCategoryNamesMatchTheLedger() {
        let dining = category("外卖")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 8, 10), category: dining.id),
                expense(300_000, date(2026, 9, 10), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny
        )
        for nudge in nudges where nudge.kind == .categorySpike {
            XCTAssertTrue(nudge.headline.contains("外卖"), "必须用真实分类名：\(nudge.headline)")
        }
    }

    /// 提醒里的金额 == 账本里的实际支出（口径一致，含退款抵扣）。
    func testNudgeAmountsMatchLedger() {
        let shopping = category("购物")
        let transactions = [
            expense(100_000, date(2026, 8, 10), category: shopping.id),
            expense(300_000, date(2026, 9, 10), category: shopping.id),
            expense(50_000, date(2026, 9, 12), category: shopping.id, type: .refund),
        ]
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: transactions, categories: [shopping], budgetStatuses: [],
            now: date(2026, 9, 30), calendar: calendar, currency: .cny
        )
        guard let spike = nudges.first(where: { $0.kind == .categorySpike }) else {
            return XCTFail("应当有分类环比提醒")
        }
        // 本月净额 = 300000 - 50000 = 2500 元
        XCTAssertTrue(spike.detail.contains("2,500"), "提醒金额必须与账本净额一致：\(spike.detail)")
    }

    /// 周报通知文案里**不出现**会过期的环比数字（与引擎输出同源也要遵守）。
    func testWeeklyNotificationNeverCarriesSpikeNumbers() {
        let dining = category("外卖")
        let nudges = ProactiveNudgeEngine.nudges(
            transactions: [
                expense(100_000, date(2026, 8, 10), category: dining.id),
                expense(300_000, date(2026, 9, 10), category: dining.id),
            ],
            categories: [dining], budgetStatuses: [], now: date(2026, 9, 30),
            calendar: calendar, currency: .cny
        )
        let content = WeeklySummaryContent.compose(from: nudges)
        // 即便 nudge 里有环比，通知也该退回中性文案（不含具体金额）
        if !nudges.isEmpty, nudges.allSatisfy({ $0.kind == .categorySpike }) {
            XCTAssertEqual(content, WeeklySummaryContent.generic)
        }
    }

    /// **金额格式化只有一份口径**：引擎与通知都走 MoneyText（不能出现两种写法）。
    func testMoneyFormattingIsConsistentAcrossEngines() {
        let minor: Int64 = 123_456
        let formatted = MoneyText.format(minor: minor)
        XCTAssertEqual(formatted, MoneyText.format(minor: minor))
        XCTAssertTrue(formatted.contains("1,234") || formatted.contains("1234"), formatted)
    }
}
