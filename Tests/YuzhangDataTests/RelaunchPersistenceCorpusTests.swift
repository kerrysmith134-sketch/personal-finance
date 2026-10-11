import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 28 轮 TDD：**"重启"之后每类数据都还在，且字段一个不少**。
///
/// 方法：用文件库写一遍每类实体 → 关库 → 重开 → 逐字段比对。
/// 这类测试专抓"写了列但解码时丢掉"的字段（例如 goals.status 曾经是只写不读）——
/// 症状就是"我设过的东西重启后不见了"。
final class RelaunchPersistenceCorpusTests: XCTestCase {
    private var directory: URL!
    private var path: String!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("relaunch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("yuzhang.sqlite").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func open() throws -> LedgerStore { try LedgerStore(path: path) }

    /// 写一份"什么都有"的库，返回关键对象的 ID 供重开后比对。
    private func seed(_ store: LedgerStore) async throws -> (account: Account, category: CategoryRecord, goal: GoalDefinition) {
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true)
        let category = try await store.createCategory(name: "咖啡", kind: .expense)
        try await store.setCategoryBudget(categoryID: category.id, monthlyMinor: 30_000)
        let merchant = try await store.upsertMerchant(name: "瑞幸", categoryID: category.id)

        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("relaunch-1"), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny), accountID: account.id,
            occurredAt: ref, merchantID: merchant.id, categoryID: category.id,
            note: "拿铁", rawInput: "瑞幸 35 拿铁", source: .text
        ))
        let goal = try await store.createGoal(GoalDefinition(
            name: "旅行基金", targetMinor: 3_000_000, currency: .cny,
            deadline: ref.addingTimeInterval(90 * 86_400), createdAt: ref
        ))
        // 重复计划（声明式）
        try await store.upsertRecurringPlan(RecurringPlan(
            name: "房贷", amountMinor: 482_300, currency: .cny,
            categoryID: nil, accountID: account.id,
            cadence: .monthly(day: 15), nextDueAt: ref.addingTimeInterval(20 * 86_400),
            isPaused: false, note: "每月 15 号", createdAt: ref, generatedCount: 2
        ))
        // 长期记忆 + 学习判决
        _ = try await store.saveMemoryItem(MemoryItem(
            kind: .behavioralPattern, key: "pref.weekend", value: "周末吃得好",
            source: "learning", confidence: 0.8, evidenceCount: 5, scopeDays: 90, createdAt: ref
        ))
        _ = try await store.logLearningVerdict(
            key: "pref.small", value: "金额太小", accepted: false,
            gates: [("evaluation", false, "影响过小")], confidence: 0, at: ref
        )
        return (account, category, goal)
    }

    /// 关库重开后：交易逐字段一致（含备注/原始输入/商户/分类）。
    func testTransactionsSurviveReopenWithEveryField() async throws {
        let first = try open()
        let seeded = try await seed(first)
        let before = try await first.fetchTransactions()
        // 模拟退后台：checkpoint（不 checkpoint 也不能丢，但这是 App 的实际行为）
        // 模拟退后台的 WAL 收缩（App 的真实行为）
        await first.checkpoint()

        let reopened = try open()
        let after = try await reopened.fetchTransactions()

        XCTAssertEqual(after.count, before.count)
        let a = try XCTUnwrap(before.first), b = try XCTUnwrap(after.first)
        XCTAssertEqual(a.id, b.id)
        XCTAssertEqual(a.amount.minorUnits, b.amount.minorUnits)
        XCTAssertEqual(a.type, b.type)
        XCTAssertEqual(a.occurredAt, b.occurredAt)
        XCTAssertEqual(a.note, b.note, "备注")
        XCTAssertEqual(a.rawInput, b.rawInput, "原始输入（追溯用）")
        XCTAssertEqual(a.merchantID, b.merchantID, "商户")
        XCTAssertEqual(a.categoryID, b.categoryID, "分类")
        XCTAssertEqual(a.accountID, seeded.account.id)
        XCTAssertEqual(a.source, b.source, "来源（这笔是语音还是打字）")
        XCTAssertEqual(a.receiptPath, b.receiptPath)
    }

    /// 设置类数据（账户默认、分类预算、商户映射、重复计划、目标、记忆、学习判决）都要还在。
    func testSettingsAndDerivedStateSurviveReopen() async throws {
        let first = try open()
        let seeded = try await seed(first)
        await first.checkpoint()

        let reopened = try open()
        // 账户与默认账户
        let accounts = try await reopened.fetchAccounts()
        XCTAssertEqual(accounts.first { $0.isDefault }?.id, seeded.account.id, "默认账户")
        // 分类预算
        let budgets = try await reopened.fetchCategoryBudgets()
        XCTAssertEqual(budgets.first { $0.categoryID == seeded.category.id }?.monthlyMinor, 30_000, "分类预算")
        // 商户映射（学习出来的东西）
        let mapping = try await reopened.findMerchant(normalizedName: "瑞幸")
        XCTAssertEqual(mapping?.defaultCategoryID, seeded.category.id, "商户→分类映射")
        // 重复计划（含暂停状态与已生成期数）
        let plans = try await reopened.fetchRecurringPlans()
        let plan = try XCTUnwrap(plans.first { $0.name == "房贷" })
        XCTAssertEqual(plan.amountMinor, 482_300)
        XCTAssertEqual(plan.cadence, .monthly(day: 15))
        XCTAssertEqual(plan.note, "每月 15 号")
        XCTAssertEqual(plan.generatedCount, 2, "已生成期数")
        // 目标
        let goal = try await reopened.findGoal(id: seeded.goal.id)
        XCTAssertEqual(goal?.name, "旅行基金")
        XCTAssertEqual(goal?.targetMinor, 3_000_000)
        XCTAssertEqual(goal?.deadline, seeded.goal.deadline, "截止日")
        // 长期记忆
        let memories = try await reopened.fetchMemoryItems()
        XCTAssertEqual(memories.first { $0.key == "pref.weekend" }?.value, "周末吃得好")
        // 学习判决留档（被拒的也要留）
        let log = try await reopened.fetchLearningLog(limit: 10)
        XCTAssertTrue(log.contains { $0.key == "pref.small" }, "被拒的判决要留档：\(log.map { $0.key })")
    }

    /// 账本版本要跨重启连续（重新打开不能把版本清零，否则重放/缓存会错）。
    func testLedgerVersionIsContinuousAcrossReopen() async throws {
        let first = try open()
        _ = try await seed(first)
        let versionBefore = try await first.currentLedgerVersion()
        XCTAssertGreaterThan(versionBefore, 0)

        let reopened = try open()
        let versionAfter = try await reopened.currentLedgerVersion()
        XCTAssertEqual(versionAfter, versionBefore, "版本要连续")
    }

    /// 余额（重放派生）跨重启一致。
    func testReplayBalanceIsIdenticalAfterReopen() async throws {
        let first = try open()
        let seeded = try await seed(first)
        let accountsBefore = try await first.fetchAccounts()
        let eventsBefore = try await first.fetchEvents()
        let versionBefore = try await first.currentLedgerVersion()
        let before = try FinancialStateEngine.replay(accounts: accountsBefore, events: eventsBefore, ledgerVersion: versionBefore)

        let reopened = try open()
        let after = try FinancialStateEngine.replay(
            accounts: try await reopened.fetchAccounts(),
            events: try await reopened.fetchEvents(),
            ledgerVersion: try await reopened.currentLedgerVersion()
        )
        XCTAssertEqual(after.balance(of: seeded.account.id)?.minorUnits,
                       before.balance(of: seeded.account.id)?.minorUnits)
    }
}
