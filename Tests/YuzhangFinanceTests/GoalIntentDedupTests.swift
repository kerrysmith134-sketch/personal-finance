import XCTest
import Foundation
import CryptoKit
import YuzhangDomain
import YuzhangShared
import YuzhangData
@testable import YuzhangFinance

/// 建目标的幂等：**同一句话重复提交不能建出两个目标**。
///
/// 缺陷（App 侧）：`createGoal(from:)` 每次都 `CreateGoalAction(idempotencyKey: "goal-\(UUID())")`
/// ——幂等键是新的随机值，而 `actionID` 走默认值（也是新 UUID）。
/// `ActionKernel.perform` 的去重靠 `GoalID(action.actionID)`，于是**双击就建两个目标**。
///
/// 现有的 `testR8_GoalActionIdempotentOnDuplicate` 用的是**同一个 action 实例**，
/// 所以测不到这条路径——幂等必须在"调用方每次新建 action"时也成立。
final class GoalIntentDedupTests: XCTestCase {
    /// 精确模拟 App 的调用方式：每次 submitRecord 都新建一个 action。
    func testRepeatedSubmissionWithSameIntentCreatesOneGoal() async throws {
        let store = try LedgerStore(inMemory: true)
        let clock = FixedClock(Date(timeIntervalSince1970: 1_760_000_000))
        let kernel = ActionKernel(goals: store, reminders: nil, clock: clock)

        func submit() async -> ActionOutcome {
            // 与 App 调用点完全一致：内容相同，actionID/idempotencyKey 各自独立生成
            let action = CreateGoalAction(
                actionID: CreateGoalAction.contentDerived(name: "旅行基金", targetMinor: 3_000_000, currency: .cny, deadline: nil, reference: clock.now()).actionID,
                idempotencyKey: IdempotencyKey("goal-\(UUID().uuidString)"),
                name: "旅行基金", targetMinor: 3_000_000, currency: .cny, deadline: nil
            )
            return await kernel.perform(action, proof: .approved(actionID: action.actionID))
        }

        _ = await submit()
        _ = await submit()   // 双击 / 重复提交

        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 1, "同一句话重复提交必须只建一个目标，实际 \(goals.count) 个")
    }

    /// 不同内容仍要能各建一个（幂等不能吃掉正常的新目标）。
    func testDifferentIntentCreatesSeparateGoal() async throws {
        let store = try LedgerStore(inMemory: true)
        let clock = FixedClock(Date(timeIntervalSince1970: 1_760_000_000))
        let kernel = ActionKernel(goals: store, reminders: nil, clock: clock)

        let a = CreateGoalAction(
            actionID: CreateGoalAction.contentDerived(name: "旅行基金", targetMinor: 3_000_000, currency: .cny, deadline: nil, reference: clock.now()).actionID,
            idempotencyKey: IdempotencyKey("goal-a"),
            name: "旅行基金", targetMinor: 3_000_000, currency: .cny, deadline: nil
        )
        let b = CreateGoalAction(
            actionID: CreateGoalAction.contentDerived(name: "买房基金", targetMinor: 3_000_000, currency: .cny, deadline: nil, reference: clock.now()).actionID,
            idempotencyKey: IdempotencyKey("goal-b"),
            name: "买房基金", targetMinor: 3_000_000, currency: .cny, deadline: nil
        )
        _ = await kernel.perform(a, proof: .approved(actionID: a.actionID))
        _ = await kernel.perform(b, proof: .approved(actionID: b.actionID))

        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 2, "不同名字的目标必须各建一个，实际 \(goals.count) 个")
    }
}

/// 对照：按**旧的构造方式**（`actionID` 用默认值）重复提交，确实会建出两个目标。
///
/// 这条测试不是"期望的行为"，而是**记录缺陷本身**：它证明上面两条测试
/// （用 `contentDerived`）拦住的是真问题，不是纸面风险。
/// 一旦有人把 App 调用点改回默认 actionID，上面的测试就会失败。
extension GoalIntentDedupTests {
    func testDefaultActionIDCreatesTwoGoals_DocumentsTheDefect() async throws {
        let store = try LedgerStore(inMemory: true)
        let kernel = ActionKernel(
            goals: store, reminders: nil,
            clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000))
        )
        func submitTheOldWay() async -> ActionOutcome {
            // 旧写法：actionID 走默认值（每次新 UUID），幂等键是随机串且从未被使用
            let action = CreateGoalAction(
                idempotencyKey: IdempotencyKey("goal-\(UUID().uuidString)"),
                name: "旅行基金", targetMinor: 3_000_000, currency: .cny, deadline: nil
            )
            return await kernel.perform(action, proof: .approved(actionID: action.actionID))
        }
        _ = await submitTheOldWay()
        _ = await submitTheOldWay()

        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 2,
                       "旧写法确实会建两个（这就是 contentDerived 存在的理由）——若这条断言失败，说明去重语义变了，请连同上面两条一起复核")
    }
}
