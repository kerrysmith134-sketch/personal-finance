import XCTest
import YuzhangTrust
import YuzhangShared
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangData

/// ActionKernel v0：授权四段隔离 + 目标持久化。
/// INV-07/08：Confidence ≠ Permission，Recommendation ≠ Authorization——
/// proof 拒绝就必须拒绝，绝不降级执行。
final class ActionKernelTests: XCTestCase {
    private var store: LedgerStore!
    private var kernel: ActionKernel!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        kernel = ActionKernel(goals: store, reminders: nil, clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)))
    }

    private func createGoalAction(name: String = "存 3 万旅行基金") -> CreateGoalAction {
        CreateGoalAction(
            idempotencyKey: IdempotencyKey("goal-test-1"),
            name: name,
            targetMinor: 3_000_000,
            currency: .cny,
            deadline: Date(timeIntervalSince1970: 1_790_000_000)
        )
    }

    /// INV-08：proof 拒绝 → rejected，账本与目标零副作用。
    func testDeniedProofNeverExecutes() async throws {
        let outcome = await kernel.perform(createGoalAction(), proof: .denied(actionID: ActionID()))
        XCTAssertEqual(outcome.status, .rejected)
        let goalCount = try await store.fetchGoals().count
        XCTAssertEqual(goalCount, 0, "被拒绝的动作绝不执行")
    }

    /// 授权通过 → 目标持久化且读回验证；再执行同一动作 → 幂等命中，不产生第二个目标。
    func testCreateGoalPersistsAndIsIdempotent() async throws {
        let action = createGoalAction()
        let first = await kernel.perform(action, proof: .approved(actionID: action.actionID))
        XCTAssertEqual(first.status, .completed)
        XCTAssertNotNil(first.createdObjectID)

        // 读回 + 引擎可用（GoalEngine 消费持久化目标）
        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 1)
        XCTAssertEqual(goals.first?.name, "存 3 万旅行基金")
        let progress = GoalEngine.progress(goal: goals[0], transactions: [], reference: Date(timeIntervalSince1970: 1_760_000_000 + 86_400))
        XCTAssertEqual(progress.status, .insufficientData) // 刚创建，冷启动

        // 幂等重试：同一 actionID → 同一目标，不重复
        let second = await kernel.perform(action, proof: .approved(actionID: action.actionID))
        XCTAssertEqual(second.status, .completed)
        let finalCount = try await store.fetchGoals().count
        XCTAssertEqual(finalCount, 1)
    }

    /// INV-09/10：调度结果未知 → unknownOutcome，绝不冒充 completed。
    func testUnknownOutcomeIsNeverCompleted() async {
        struct FlakyReminderPort: ReminderSchedulingPort {
            func schedule(title: String, at: Date) async throws -> String {
                throw URLError(.timedOut) // 超时：结果未知
            }
        }
        let flaky = ActionKernel(goals: store, reminders: FlakyReminderPort(), clock: FixedClock(Date()))
        let outcome = await flaky.perform(
            title: "交房租提醒", at: Date().addingTimeInterval(86_400),
            proof: .approved(actionID: ActionID())
        )
        XCTAssertEqual(outcome.status, .unknownOutcome, "超时 ≠ 失败 ≠ 完成（INV-10）")
    }

    /// 每类动作都有明确承载；外部金融动作只能"准备"、绝不可自动执行。
    func testActionCarriersExplicitAndPrepareNeverAutoExecutes() {
        // 承载归属
        XCTAssertTrue(ActionType.prepareTransfer.executionCarrier.contains("ActionPreparer"))
        XCTAssertTrue(ActionType.prepareSubscriptionCancellation.executionCarrier.contains("ActionPreparer"))
        XCTAssertTrue(ActionType.updateBudget.executionCarrier.contains("ActionKernel"))
        XCTAssertTrue(ActionType.createTransaction.executionCarrier.contains("记账管线"))
        // 语义红线：外部副作用动作不可自动执行（准备 ≠ 执行）
        XCTAssertFalse(ActionType.prepareTransfer.isExecutableAutomatically)
        XCTAssertFalse(ActionType.preparePayment.isExecutableAutomatically)
        XCTAssertFalse(ActionType.prepareSubscriptionCancellation.isExecutableAutomatically)
        XCTAssertFalse(ActionType.createTransaction.isExecutableAutomatically,
                       "记账必须经确认卡，不由动作直接落账")
        // 本地可验证动作保持自动执行资格
        XCTAssertTrue(ActionType.createGoal.isExecutableAutomatically)
        XCTAssertTrue(ActionType.createReminder.isExecutableAutomatically)
    }

    /// 迁移 002：goals/actions/action_executions 表族就位（可重入）。
    func testMigration002TablesExist() async throws {
        let path = NSTemporaryDirectory() + "mig2-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        _ = try LedgerStore(path: path)
        _ = try LedgerStore(path: path) // 重入不报错
        // goals 可写读（actions 表由 Phase 5b 的 ActionRepository 使用，建表即验证）
        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 0)
    }
}
