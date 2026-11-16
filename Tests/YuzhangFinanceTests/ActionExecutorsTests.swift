import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// S1 第 3 步：**三个执行器 + verify + undo**（PRD v3 / docs/37 §四）。
///
/// 设计要点（四段分离）：
/// - execute 只负责"动"（确定性、幂等），并把**恢复所需数据**编码成 undoJSON；
/// - verify 独立读回，不一致就是 failed（Execution ≠ Completion）；
/// - undo 把状态精确恢复，再 verify 一次（INV-22 撤销必达）。
/// 三个动作都不动真钱（S1 边界）。
final class ActionExecutorsTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        return (store, account.id)
    }

    private func envelopeID() -> ActionEnvelopeID { ActionEnvelopeID() }

    // MARK: - 改预算

    func testBudgetAdjustExcuteVerifyUndo() async throws {
        let (store, _) = try await makeStore()
        let category = try await store.createCategory(name: "测试预算", kind: .expense)
        // 先设一个旧预算，验证 undo 恢复到**旧值**而不是清空
        try await store.setCategoryBudget(categoryID: category.id, monthlyMinor: 100_000)

        let executor = BudgetAdjustExecutor(budgets: store, categories: store)
        let payload = """
        {"categoryID":"\(category.id.rawValue.uuidString)","monthlyMinor":150000}
        """
        let executed = try await executor.execute(payloadJSON: payload, envelopeID: envelopeID())
        XCTAssertEqual(executed.status, .executed)
        XCTAssertEqual(executed.status, .executed)
        let undoJSON = try XCTUnwrap(executed.undoJSON)

        let verifyResult = try await executor.verify(payloadJSON: payload, envelopeID: envelopeID())
        XCTAssertEqual(verifyResult.status, .verified, verifyResult.failureReason ?? "")

        let undone = try await executor.undo(undoJSON: undoJSON, envelopeID: envelopeID())
        XCTAssertEqual(undone.status, .verified, undone.failureReason ?? "")
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertEqual(budgets.first { $0.categoryID == category.id }?.monthlyMinor, 100_000,
                       "撤销必须回到执行前的旧预算")
    }

    /// 执行前没有预算 → 撤销后也没有（不能把"没有"变成 0）。
    func testBudgetAdjustUndoRestoresAbsentBudget() async throws {
        let (store, _) = try await makeStore()
        let category = try await store.createCategory(name: "测试新预算", kind: .expense)
        let executor = BudgetAdjustExecutor(budgets: store, categories: store)
        let payload = """
        {"categoryID":"\(category.id.rawValue.uuidString)","monthlyMinor":80000}
        """
        let executed = try await executor.execute(payloadJSON: payload, envelopeID: envelopeID())
        let undoJSON = try XCTUnwrap(executed.undoJSON)
        _ = try await executor.undo(undoJSON: undoJSON, envelopeID: envelopeID())
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertNil(budgets.first { $0.categoryID == category.id })
    }

    // MARK: - 批量改分类

    func testBatchCategorizeExecuteVerifyUndo() async throws {
        let (store, account) = try await makeStore()
        let dining = try await store.createCategory(name: "测试餐饮", kind: .expense)
        let traffic = try await store.createCategory(name: "测试交通", kind: .expense)

        let first = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("batch-1"), type: .expense,
            amount: Money(unchecked: 3_000, currency: .cny),
            accountID: account, occurredAt: ref, categoryID: dining.id, source: .manual
        ))
        let second = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("batch-2"), type: .expense,
            amount: Money(unchecked: 2_000, currency: .cny),
            accountID: account, occurredAt: ref, categoryID: traffic.id, source: .manual
        ))

        let executor = BatchCategorizeExecutor(ledger: store, metadata: store)
        let payload = """
        {"transactionIDs":["\(first.id.rawValue.uuidString)","\(second.id.rawValue.uuidString)"],
         "categoryID":"\(dining.id.rawValue.uuidString)"}
        """
        let executed = try await executor.execute(payloadJSON: payload, envelopeID: envelopeID())
        let undoJSON = try XCTUnwrap(executed.undoJSON)
        let verified = try await executor.verify(payloadJSON: payload, envelopeID: envelopeID())
        XCTAssertEqual(verified.status, .verified, verified.failureReason ?? "")

        let undone = try await executor.undo(undoJSON: undoJSON, envelopeID: envelopeID())
        XCTAssertEqual(undone.status, .verified, undone.failureReason ?? "")
        let firstAfter = try await store.fetchTransaction(first.id)
        let secondAfter = try await store.fetchTransaction(second.id)
        XCTAssertEqual(firstAfter?.categoryID, dining.id, "第一笔回到原分类")
        XCTAssertEqual(secondAfter?.categoryID, traffic.id, "第二笔回到原分类（撤销必须逐笔精确）")
    }

    /// 部分 tx 不存在 → execute 失败（不能"改了一部分还报成功"）。
    func testBatchCategorizeFailsWhenAnyTransactionMissing() async throws {
        let (store, _) = try await makeStore()
        let category = try await store.createCategory(name: "测试缺失", kind: .expense)
        let executor = BatchCategorizeExecutor(ledger: store, metadata: store)
        let payload = """
        {"transactionIDs":["\(UUID().uuidString)"],"categoryID":"\(category.id.rawValue.uuidString)"}
        """
        do {
            _ = try await executor.execute(payloadJSON: payload, envelopeID: envelopeID())
            XCTFail("不存在的交易应让执行失败")
        } catch let error as ActionExecutionError {
            guard case .preconditionFailed = error else {
                return XCTFail("期望 preconditionFailed，实际 \(error)")
            }
        }
    }

    // MARK: - 建目标

    func testGoalCreateExecuteVerifyUndo() async throws {
        let (store, _) = try await makeStore()
        let executor = GoalCreateExecutor(goals: store, deleting: store)
        let payload = """
        {"name":"旅行基金","targetMinor":500000,"currency":"CNY"}
        """
        let executed = try await executor.execute(payloadJSON: payload, envelopeID: envelopeID())
        let undoJSON = try XCTUnwrap(executed.undoJSON)
        let verified = try await executor.verify(payloadJSON: payload, envelopeID: envelopeID())
        XCTAssertEqual(verified.status, .verified, verified.failureReason ?? "")
        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 1)

        let undone = try await executor.undo(undoJSON: undoJSON, envelopeID: envelopeID())
        XCTAssertEqual(undone.status, .verified, undone.failureReason ?? "")
        let goalsAfter = try await store.fetchGoals()
        XCTAssertTrue(goalsAfter.isEmpty, "撤销后目标必须消失")
    }

    // MARK: - 载荷校验与注册表

    func testInvalidPayloadIsRejected() async throws {
        let (store, _) = try await makeStore()
        let executor = BudgetAdjustExecutor(budgets: store, categories: store)
        do {
            _ = try await executor.execute(payloadJSON: "{}", envelopeID: envelopeID())
            XCTFail("缺字段的载荷必须被拒绝")
        } catch let error as ActionExecutionError {
            guard case .invalidPayload = error else {
                return XCTFail("期望 invalidPayload，实际 \(error)")
            }
        }
    }

    func testRegistryReturnsExecutorPerCapability() throws {
        let registry = ActionExecutorRegistry(executors: [])
        XCTAssertNil(registry.executor(for: .budgetAdjust), "空注册表不能凭空造执行器")
    }
}
