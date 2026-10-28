import XCTest
import Foundation
@testable import YuzhangAI

/// P1-4：检查点落盘 + 工具结果复用 = **进程重启后能续跑**（不只是同进程内重试）。
final class AgentResumeAfterRestartTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-agent-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let directory { try? FileManager.default.removeItem(at: directory) }
    }

    private final class Planner: AgentPlanner {
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
            [ToolCall(tool: "echo")]
        }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
            "答案"
        }
    }

    func testResumeReusesPersistedToolOutputAfterNewStoreInstance() async {
        let key = "ask-resume-1"
        // 1) 模拟"上次进程被杀前"的检查点：已执行 echo，且**已拿到真实输出**
        let beforeRestart = FileAgentCheckpointStore(directory: directory)
        await beforeRestart.save(AgentCheckpoint(
            question: "这个月还能花多少",
            phase: .toolExecution,
            executedCalls: [ToolCall(tool: "echo")],
            toolResults: [ToolResult(call: ToolCall(tool: "echo"), output: "OLD-OUTPUT", isError: false)]
        ), forKey: key)

        // 2) "重启"：全新 store 实例读同一目录；工具实现此时会返回 NEW-OUTPUT
        let afterRestart = FileAgentCheckpointStore(directory: directory)
        let tool = AgentTool(name: "echo", description: "回显", arguments: []) { _ in "NEW-OUTPUT" }
        let outcome = await AgentRuntime.run(
            question: "这个月还能花多少",
            availableTools: [tool],
            planner: Planner(),
            checkpointKey: key,
            checkpointStore: afterRestart
        )
        XCTAssertTrue(outcome.trace.resumed, "应当从落盘检查点续跑")
        XCTAssertEqual(outcome.turn.toolResults.count, 1)
        XCTAssertEqual(outcome.turn.toolResults.first?.output, "OLD-OUTPUT",
                       "续跑必须复用检查点里的真实输出，而不是重跑工具")
    }
}
