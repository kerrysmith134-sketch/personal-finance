import XCTest
import YuzhangFinance
import YuzhangTrust
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// Action 10 类动作的承载闭环：updateMemory（过防火墙）/ updateBudget（写读验证）/
/// scheduleReview（复用提醒通道）。其余类型的承载（管线/规划引擎/准备器）在各自测试覆盖。
final class ActionExecutorsTests: XCTestCase {
    private var store: LedgerStore!
    private var kernel: ActionKernel!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        kernel = ActionKernel(goals: store, reminders: nil, clock: FixedClock(ref),
                              memory: store, budget: store)
    }

    private func actionID() -> ActionID { ActionID() }

    // MARK: updateMemory

    func testUserStatedMemoryAcceptedAndPersisted() async throws {
        let outcome = await kernel.perform(
            UpdateMemoryAction(key: "preference.weekend", value: "周末不设上限", isUserStated: true),
            proof: .approved(actionID: actionID())
        )
        XCTAssertEqual(outcome.status, .completed, outcome.reason)
        let active = try await store.fetchMemoryItems().filter(\.isActive)
        XCTAssertTrue(active.contains { $0.key == "preference.weekend" && $0.kind == .explicitPreference })
    }

    /// 受保护领域不可写（Learning Firewall 的 Risk Gate 在动作层同样生效）。
    func testProtectedMemoryKeyRejected() async {
        let outcome = await kernel.perform(
            UpdateMemoryAction(key: "ledger.balance", value: "把余额改成 100 万", isUserStated: true),
            proof: .approved(actionID: actionID())
        )
        XCTAssertEqual(outcome.status, .rejected)
        XCTAssertTrue(outcome.reason.contains("学习防火墙"))
    }

    /// 非用户陈述且证据不足 → 防火墙拒绝（动作层绝不代填证据数）。
    func testThinLearnedMemoryRejected() async {
        let outcome = await kernel.perform(
            UpdateMemoryAction(key: "pattern.spending.coffee", value: "每天咖啡", isUserStated: false),
            proof: .approved(actionID: actionID())
        )
        XCTAssertEqual(outcome.status, .rejected, "默认 1/1 证据不足，必须被拒")
        XCTAssertTrue(outcome.reason.contains("学习防火墙"))
    }

    /// 有真实证据的非用户陈述 → 正常通过（学习闭环不被误伤）。
    func testEvidencedLearnedMemoryAccepted() async {
        let outcome = await kernel.perform(
            UpdateMemoryAction(key: "pattern.spending.coffee", value: "每周约 5 次咖啡",
                               isUserStated: false, evidenceCount: 8, observationCount: 8),
            proof: .approved(actionID: actionID())
        )
        XCTAssertEqual(outcome.status, .completed, outcome.reason)
    }

    func testUpdateMemoryDeniedWithoutPort() async {
        let bare = ActionKernel(goals: store, reminders: nil, clock: FixedClock(ref))
        let outcome = await bare.perform(
            UpdateMemoryAction(key: "preference.x", value: "v", isUserStated: true),
            proof: .approved(actionID: actionID())
        )
        XCTAssertEqual(outcome.status, .failed)
        XCTAssertTrue(outcome.reason.contains("通道不可用"))
    }

    // MARK: updateBudget

    func testSetAndClearMonthlyBudget() async throws {
        let set = await kernel.perform(UpdateBudgetAction(monthlyMinor: 500_000),
                                       proof: .approved(actionID: actionID()))
        XCTAssertEqual(set.status, .completed, set.reason)
        let budget = try await store.monthlyBudget()
        XCTAssertEqual(budget, 500_000, "写后读回一致（INV-09 验证）")

        let clear = await kernel.perform(UpdateBudgetAction(monthlyMinor: nil),
                                         proof: .approved(actionID: actionID()))
        XCTAssertEqual(clear.status, .completed, clear.reason)
        let cleared = try await store.monthlyBudget()
        XCTAssertNil(cleared)
    }

    func testBudgetMustBePositive() async {
        let outcome = await kernel.perform(UpdateBudgetAction(monthlyMinor: -1),
                                           proof: .approved(actionID: actionID()))
        XCTAssertEqual(outcome.status, .failed)
        XCTAssertTrue(outcome.reason.contains("必须大于 0"))
    }

    func testBudgetDeniedWithoutAuthorization() async {
        let outcome = await kernel.perform(UpdateBudgetAction(monthlyMinor: 500_000),
                                           proof: .denied(actionID: actionID()))
        XCTAssertEqual(outcome.status, .rejected, "R3 动作拒绝就不执行（INV-08）")
    }

    // MARK: scheduleReview

    func testScheduleReviewFailsWithoutReminderPort() async {
        let outcome = await kernel.performReview(
            title: "月度回顾", at: ref.addingTimeInterval(86_400),
            proof: .approved(actionID: actionID())
        )
        XCTAssertEqual(outcome.status, .failed, "未注入提醒端口时诚实失败")
        XCTAssertTrue(outcome.reason.contains("提醒调度不可用"))
    }

    // MARK: 10 类动作全有承载

    func testEveryActionTypeHasACarrier() {
        for type in ActionType.allCases {
            XCTAssertFalse(type.executionCarrier.isEmpty, "\\(type.rawValue) 缺少承载说明")
            XCTAssertTrue(type.isImplemented, "\\(type.rawValue) 应有承载（\\(type.executionCarrier)）")
        }
        // 承载正确性抽查
        XCTAssertEqual(ActionType.createTransaction.executionCarrier, "记账管线（NL → Draft → 确认卡）；动作本身只产生草稿，绝不直接落账")
        XCTAssertTrue(ActionType.prepareTransfer.executionCarrier.contains("ActionPreparer"))
    }
}
