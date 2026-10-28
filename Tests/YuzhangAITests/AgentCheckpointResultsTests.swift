import XCTest
import Foundation
@testable import YuzhangAI

/// P1-4：检查点必须携带**工具结果**，恢复后不只是"调了什么"，连"拿到什么"也能续上。
final class AgentCheckpointResultsTests: XCTestCase {
    private func checkpoint(results: [ToolResult]) -> AgentCheckpoint {
        AgentCheckpoint(
            question: "这个月还能花多少",
            phase: .toolExecution,
            executedCalls: results.map(\.call),
            toolResults: results
        )
    }

    func testCheckpointRoundTripsToolResults() throws {
        let results = [
            ToolResult(call: ToolCall(tool: "safe_to_spend"), output: "{\"safe_minor\":100000}", isError: false),
            ToolResult(call: ToolCall(tool: "get_budgets", arguments: ["m": "10"]), output: "[]", isError: false),
        ]
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let data = try encoder.encode(checkpoint(results: results))
        let decoded = try decoder.decode(AgentCheckpoint.self, from: data)
        XCTAssertEqual(decoded.toolResults, results)
        XCTAssertEqual(decoded.executedCalls.count, 2)
    }

    /// 旧检查点（没有 toolResults 字段）必须能解码——不能因为加字段让历史断点全部失效。
    func testOldCheckpointWithoutResultsStillDecodes() throws {
        let json = """
        {"question":"测试","phase":"toolExecution","executedCalls":[{"tool":"safe_to_spend","arguments":{}}]}
        """
        let decoded = try JSONDecoder().decode(AgentCheckpoint.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.executedCalls.count, 1)
        XCTAssertTrue(decoded.toolResults.isEmpty)
    }

    /// 运行结束后写下的检查点必须含真实输出（下次恢复可复用）。
    func testRuntimeWritesResultsIntoCheckpoint() async {
        final class FakePlanner: AgentPlanner {
            func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
                [ToolCall(tool: "echo")]
            }
            func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
                "好的"
            }
        }
        let store = InMemoryCheckpointStore()
        let tool = AgentTool(name: "echo", description: "回显", arguments: []) { _ in "{\"v\":1}" }
        _ = await AgentRuntime.run(
            question: "测试",
            availableTools: [tool],
            planner: FakePlanner(),
            checkpointKey: "k1",
            checkpointStore: store
        )
        let saved = await store.load(forKey: "k1")
        XCTAssertEqual(saved?.phase, .done)
        XCTAssertEqual(saved?.toolResults.count, 1, "检查点要带真实输出，恢复才能复用")
        XCTAssertEqual(saved?.toolResults.first?.output, "{\"v\":1}")
    }
}
