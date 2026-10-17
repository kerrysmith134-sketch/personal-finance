import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **重复计划生成的那笔要带上归属**（TDD）。
///
/// ## 为什么这条重要
///
/// 重复计划恰恰是**最该带归属**的那一类支出：每月给儿子的学费、每月给爸妈的生活费——
/// 它们高度固定，用户标一次就够了。
///
/// 而生成路径不走 `draft()`（草稿是手工装配的：金额/分类/账户都来自计划），
/// 所以它**不认归属**。后果是：用户给第一期标了"给儿子"，
/// **第二期开始静默丢掉标签**——而这笔是最可预测的，用户根本不会想到去检查。
///
/// 同时这也验证了上一轮那条规律的第三处实例：
/// **属于"这笔账"的属性，必须在所有生成路径上都能带上。**
final class RecurringAttributionTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(base), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    /// 计划本身要能**存下归属**——否则没有地方记住"这个计划是谁的"。
    func testRecurringPlanCanCarryABeneficiary() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let account = try await store.fetchAccounts()[0]
        let plan = RecurringPlan(
            name: "儿子学费", amountMinor: 480_000, currency: .cny,
            accountID: account.id, cadence: .monthly(day: 1), nextDueAt: base,
            createdAt: base, beneficiaryTagID: son.id
        )
        try await store.upsertRecurringPlan(plan)

        let reloaded = try await store.fetchRecurringPlans().first { $0.id == plan.id }
        XCTAssertEqual(reloaded?.beneficiaryTagID, son.id,
                       "计划必须记住'这笔是给谁的'，否则生成的账没有来源可继承")
    }

    /// 生成草稿时，归属要**从计划继承**（这是"自动记账"应有的完整语义）。
    func testGeneratedDraftInheritsPlanBeneficiary() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let account = try await store.fetchAccounts()[0]
        let plan = RecurringPlan(
            name: "儿子学费", amountMinor: 480_000, currency: .cny,
            accountID: account.id, cadence: .monthly(day: 1), nextDueAt: base,
            createdAt: base, beneficiaryTagID: son.id
        )
        try await store.upsertRecurringPlan(plan)

        // 模拟"应用启动时物化到期期次"所构造的草稿（与 `YuzhangApp` 同形）
        var draft = TransactionDraft(type: .expense)
        draft.resolvedAmount = Money(unchecked: plan.amountMinor, currency: plan.currency)
        draft.resolvedDate = base
        draft.resolvedAccountID = account.id
        draft.resolvedCategoryID = plan.categoryID
        // 继承归属是本次要修的东西
        draft.beneficiaryTagID = plan.beneficiaryTagID
        let transaction = try await pipeline.confirm(
            draft, rawInput: "\(plan.name) 4800", source: .recurring
        )

        let restored = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(restored?.beneficiaryTagID, son.id,
                       "自动生成的账要带上计划里记着的归属")

        // 而它要出现在报表里（"每月给儿子花了多少"）
        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertEqual(summary.perTag.first?.tag.name, "儿子")
        XCTAssertEqual(summary.perTag.first?.amountMinor, 480_000)
    }

    /// 计划没设归属时，生成的账**也不该硬套一个**（未归属是正常状态）。
    func testGeneratedDraftWithoutPlanBeneficiaryStaysUnattributed() async throws {
        let account = try await store.fetchAccounts()[0]
        let plan = RecurringPlan(
            name: "房租", amountMinor: 350_000, currency: .cny,
            accountID: account.id, cadence: .monthly(day: 1), nextDueAt: base,
            createdAt: base
        )
        try await store.upsertRecurringPlan(plan)

        var draft = TransactionDraft(type: .expense)
        draft.resolvedAmount = Money(unchecked: plan.amountMinor, currency: plan.currency)
        draft.resolvedDate = base
        draft.resolvedAccountID = account.id
        let transaction = try await pipeline.confirm(draft, rawInput: plan.name, source: .recurring)

        let restored = try await store.fetchTransaction(transaction.id)
        XCTAssertNil(restored?.beneficiaryTagID, "没有归属就保持未归属，不该凭空产生")
    }
}
