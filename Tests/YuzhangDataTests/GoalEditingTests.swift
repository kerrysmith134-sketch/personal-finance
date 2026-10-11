import XCTest
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 27 轮 TDD：**目标的可编辑闭环**。
///
/// 目标此前**只能创建**：写错金额或改主意就永远卡住，
/// 而错误的目标会持续参与决策硬门槛与"每月需存"的计算——错误的建议会一直跟着用户。
final class GoalEditingTests: XCTestCase {
    private var store: LedgerStore!
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
    }

    private func makeGoal(name: String = "旅行基金", target: Int64 = 3_000_000, deadline: Date? = nil) async throws -> GoalDefinition {
        try await store.createGoal(GoalDefinition(
            name: name, targetMinor: target, currency: .cny, deadline: deadline, createdAt: now
        ))
    }

    /// 改金额/名称/截止日都要能落库并读回。
    func testUpdateGoalChangesNameAmountAndDeadline() async throws {
        let goal = try await makeGoal()
        let deadline = now.addingTimeInterval(90 * 86_400)
        let updated = try await store.updateGoal(
            id: goal.id, name: "换手机", targetMinor: 899_900, deadline: deadline
        )
        XCTAssertEqual(updated.name, "换手机")
        XCTAssertEqual(updated.targetMinor, 899_900)
        XCTAssertEqual(updated.deadline, deadline)
        XCTAssertEqual(updated.createdAt, goal.createdAt, "创建时间不该被改")

        let reloaded = try await store.findGoal(id: goal.id)
        XCTAssertEqual(reloaded?.name, "换手机")
        XCTAssertEqual(reloaded?.targetMinor, 899_900)
    }

    /// 金额必须为正（0 或负数没有意义，且会让"进度%"算出 NaN/负数）。
    func testUpdateRejectsNonPositiveAmount() async throws {
        let goal = try await makeGoal()
        do {
            _ = try await store.updateGoal(id: goal.id, name: "x", targetMinor: 0, deadline: nil)
            XCTFail("0 元目标应当被拒绝")
        } catch {
            let still = try await store.findGoal(id: goal.id)
            XCTAssertEqual(still?.targetMinor, 3_000_000, "拒绝后不该改动原有目标")
        }
    }

    /// 空名字要拒绝（列表里会出现一个没有名字的目标）。
    func testUpdateRejectsEmptyName() async throws {
        let goal = try await makeGoal()
        do {
            _ = try await store.updateGoal(id: goal.id, name: "   ", targetMinor: 100_000, deadline: nil)
            XCTFail("空名字应当被拒绝")
        } catch {
            let still = try await store.findGoal(id: goal.id)
            XCTAssertEqual(still?.name, "旅行基金")
        }
    }

    /// 改一个不存在的目标要**明确报错**，不能静默成功（否则界面显示成功但什么都没变）。
    func testUpdateUnknownGoalFailsLoudly() async throws {
        do {
            _ = try await store.updateGoal(id: GoalID(), name: "幽灵", targetMinor: 100_000, deadline: nil)
            XCTFail("不存在的目标不该更新成功")
        } catch {
            // 明确失败即可
        }
    }

    /// 删除：删掉之后读不到，且不影响其他目标。
    func testDeleteGoalRemovesOnlyThatGoal() async throws {
        let keep = try await makeGoal(name: "保留")
        let drop = try await makeGoal(name: "删掉")
        try await store.deleteGoal(id: drop.id)

        let remaining = try await store.fetchGoals()
        XCTAssertEqual(remaining.map { $0.name }, ["保留"])
        let kept = try await store.findGoal(id: keep.id)
        let dropped = try await store.findGoal(id: drop.id)
        XCTAssertNotNil(kept)
        XCTAssertNil(dropped)
    }

    /// 删了之后重名新建是允许的（不该被残留唯一约束挡住）。
    func testCanRecreateAfterDelete() async throws {
        let first = try await makeGoal(name: "应急金")
        try await store.deleteGoal(id: first.id)
        let second = try await makeGoal(name: "应急金")
        XCTAssertNotEqual(first.id, second.id)
        let all = try await store.fetchGoals()
        XCTAssertEqual(all.count, 1)
    }
}
