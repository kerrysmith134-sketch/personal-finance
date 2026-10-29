import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
@testable import yuzhang

/// 建目标幂等的**真实路径**验证（不是只测工厂函数）。
///
/// 缺陷：`createGoal(from:)` 曾按 `actionID` 默认值（每次新 UUID）构造动作，
/// 而 `ActionKernel.perform` 的去重正是靠 `GoalID(action.actionID)`
/// ——于是双击「存 3 万旅行基金」会建出两个目标，幂等形同虚设。
final class GoalDedupE2ETests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-goaldup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testRepeatedGoalSentenceCreatesOneGoal() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())

        // 双击：同一句话连提交两次（模型层不做防抖，幂等必须自己挡住）
        let first = await model.createGoal(from: "存 3 万旅行基金")
        let second = await model.createGoal(from: "存 3 万旅行基金")

        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 1, "同一句话重复提交只能建一个目标，实际 \(goals.count) 个")
        XCTAssertTrue(first.contains("已创建") || second.contains("已创建"),
                      "其中一次应报创建成功：\(first) / \(second)")
    }

    @MainActor
    func testDifferentGoalSentenceCreatesSeparateGoal() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())

        _ = await model.createGoal(from: "存 3 万旅行基金")
        _ = await model.createGoal(from: "存 5 万买房基金")

        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.count, 2, "不同名字的目标要各建一个，实际 \(goals.count) 个")
    }
}
