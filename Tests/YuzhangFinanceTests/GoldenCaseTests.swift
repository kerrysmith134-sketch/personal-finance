import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData
import YuzhangProduct

/// S1 第 6 步：**Golden Cases G1–G3**（docs/37 §九）——端到端自动化验收。
///
/// 每个用例都走完整链路：确定性候选 → 执行信封（proposed）→ 人确认 → 执行 → 读回验证
/// → 撤销 → 读回确认。全部本地完成，**不需要云端 Key、不需要网络**（INV-18/24）。
final class GoldenCaseTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "工资卡", type: .bank, currency: .cny)
        return (store, account.id)
    }

    private func runner(_ store: LedgerStore) -> ActionEnvelopeRunner {
        ActionEnvelopeRunner(store: store, registry: ActionExecutorRegistry(executors: [
            BudgetAdjustExecutor(budgets: store, categories: store),
            BatchCategorizeExecutor(ledger: store, metadata: store),
            GoalCreateExecutor(goals: store, deleting: store),
        ]))
    }

    // MARK: - G1：预算调整（发现超支 → 提议 → 批准 → 生效 → 可撤销）

    func testG1BudgetAdjustGoldenCase() async throws {
        let (store, account) = try await makeStore()
        let dining = try await store.createCategory(name: "测试餐饮", kind: .expense)
        // 造 3 个月稳定餐饮支出（每月 ¥1,200）
        for month in 1...3 {
            let at = calendar.date(byAdding: .month, value: -month, to: ref)!
            for day in 0..<4 {
                _ = try await store.record(LedgerRecordCommand(
                    idempotencyKey: IdempotencyKey("g1-\(month)-\(day)"), type: .expense,
                    amount: Money(unchecked: 30_000, currency: .cny),
                    accountID: account,
                    occurredAt: at.addingTimeInterval(-Double(day) * 86_400),
                    categoryID: dining.id, source: .manual
                ))
            }
        }
        let plan = BudgetSuggestionEngine.plan(
            transactions: try await store.fetchTransactions(),
            categories: try await store.fetchCategories(),
            goals: [], incomeModel: nil,
            now: ref, calendar: calendar, currency: .cny
        )
        let suggestion = try XCTUnwrap(plan.suggestions.first { $0.categoryID == dining.id },
                                       "3 个月稳定支出应给出预算建议")
        let candidate = try XCTUnwrap(ActionCandidateBuilder.budgetAdjust(
            suggestion: suggestion, currentBudgetMinor: nil
        ))
        // 证据与影响预览必须齐全（决策卡没有这些东西就不能给人看）
        XCTAssertFalse(candidate.evidence.isEmpty)
        XCTAssertTrue(candidate.previewText.contains("预算"))

        let runner = runner(store)
        let proposed = try await runner.propose(try candidate.envelope(at: ref))
        XCTAssertEqual(proposed.envelope.state, .proposed)

        _ = try await runner.authorize(id: proposed.envelope.id, at: ref.addingTimeInterval(60))
        let executed = try await runner.executeAuthorized(
            id: proposed.envelope.id, at: ref.addingTimeInterval(120)
        )
        XCTAssertEqual(executed.envelope.state, .verified, executed.envelope.failureReason ?? "")
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertEqual(budgets.first { $0.categoryID == dining.id }?.monthlyMinor, suggestion.suggestedMinor,
                       "批准后预算必须真的生效")

        // 撤销：回到"没有预算"，并留审计
        let revoked = try await runner.undo(id: proposed.envelope.id, at: ref.addingTimeInterval(180))
        XCTAssertEqual(revoked.envelope.state, .revoked)
        let after = try await store.fetchCategoryBudgets()
        XCTAssertNil(after.first { $0.categoryID == dining.id })
        let audit = try await store.fetchActionAudit(envelopeID: proposed.envelope.id)
        XCTAssertEqual(audit.map(\.event), ["proposed", "authorized", "executing", "verified", "revoked"])
    }

    // MARK: - G2：批量改分类（2 笔未分类 → 一次批准 → 全改 → 可撤销）

    func testG2BatchCategorizeGoldenCase() async throws {
        let (store, account) = try await makeStore()
        let dining = try await store.createCategory(name: "测试外卖", kind: .expense)
        var ids: [TransactionID] = []
        for index in 0..<2 {
            let tx = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("g2-\(index)"), type: .expense,
                amount: Money(unchecked: 2_500, currency: .cny),
                accountID: account, occurredAt: ref.addingTimeInterval(-Double(index) * 3_600),
                categoryID: nil, source: .text
            ))
            ids.append(tx.id)
        }
        let candidate = try XCTUnwrap(ActionCandidateBuilder.batchCategorize(
            target: dining, transactionIDs: ids, previousCategories: [:]
        ))
        let runner = runner(store)
        let proposed = try await runner.propose(try candidate.envelope(at: ref))
        _ = try await runner.authorize(id: proposed.envelope.id)
        let executed = try await runner.executeAuthorized(id: proposed.envelope.id)
        XCTAssertEqual(executed.envelope.state, .verified, executed.envelope.failureReason ?? "")

        for id in ids {
            let tx = try await store.fetchTransaction(id)
            XCTAssertEqual(tx?.categoryID, dining.id, "批准后两笔都要归到目标分类")
        }

        _ = try await runner.undo(id: proposed.envelope.id)
        for id in ids {
            let tx = try await store.fetchTransaction(id)
            XCTAssertNil(tx?.categoryID, "撤销后回到未分类")
        }
    }

    // MARK: - G3：建目标（不依赖云端/网络）

    func testG3GoalCreateGoldenCaseWithoutCloud() async throws {
        let (store, _) = try await makeStore()
        let candidate = try XCTUnwrap(ActionCandidateBuilder.goalCreate(
            name: "旅行基金", targetMinor: 500_000, currency: .cny,
            monthlySurplusMinor: 100_000, monthsToGoal: 5
        ))
        // 该用例**不注入任何 AI/网络依赖**：候选来自确定性输入 + 本地账本。
        let runner = runner(store)
        let proposed = try await runner.propose(try candidate.envelope(at: ref))
        _ = try await runner.authorize(id: proposed.envelope.id)
        let executed = try await runner.executeAuthorized(id: proposed.envelope.id)
        XCTAssertEqual(executed.envelope.state, .verified, executed.envelope.failureReason ?? "")
        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.map(\.name), ["旅行基金"])

        _ = try await runner.undo(id: proposed.envelope.id)
        let after = try await store.fetchGoals()
        XCTAssertTrue(after.isEmpty, "撤销后目标消失（INV-22）")
    }

    // MARK: - 注意力预算：候选构建器必须"少而准"

    func testCandidateBuilderAvoidsNoise() {
        // 单笔交易不值得一张决策卡
        XCTAssertNil(ActionCandidateBuilder.batchCategorize(
            target: CategoryRecord(name: "餐饮", kind: .expense),
            transactionIDs: [TransactionID()], previousCategories: [:]
        ))
        // 目标金额为 0 / 没有结余 → 不提议
        XCTAssertNil(ActionCandidateBuilder.goalCreate(
            name: "空目标", targetMinor: 0, currency: .cny,
            monthlySurplusMinor: 100_000, monthsToGoal: 5
        ))
        XCTAssertNil(ActionCandidateBuilder.goalCreate(
            name: "无结余", targetMinor: 100_000, currency: .cny,
            monthlySurplusMinor: 0, monthsToGoal: 5
        ))
    }

    /// 同一候选反复构建 → 同一幂等键（刷新不会开出第二张决策卡）。
    func testCandidateIdempotencyKeyIsStable() throws {
        let suggestion = BudgetSuggestion(
            categoryID: CategoryID(), categoryName: "餐饮", suggestedMinor: 150_000,
            activeMonths: 3, windowMonths: 6, confidence: 0.8, explanation: "近 3 个月月均支出"
        )
        let first = try XCTUnwrap(ActionCandidateBuilder.budgetAdjust(
            suggestion: suggestion, currentBudgetMinor: nil
        ))
        let second = try XCTUnwrap(ActionCandidateBuilder.budgetAdjust(
            suggestion: suggestion, currentBudgetMinor: nil
        ))
        XCTAssertEqual(first.idempotencyKey, second.idempotencyKey)
    }
}
