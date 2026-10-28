import XCTest
import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangShared
@testable import YuzhangAI

/// B-40/B-43：Agent 工具里的"未来现金推演"必须走发布门 + 快照现金。
final class AgentToolGateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func snapshot(completeness: FinancialSnapshot.Completeness,
                          cash: Int64?) -> AgentSnapshot {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        return AgentSnapshot(
            transactions: [], categories: [], accounts: [account],
            goals: [], recurring: [], incomeModel: nil, forecast: nil, profile: nil,
            sheet: nil, timeline: nil, bufferMinor: 0,
            reference: now, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            availableCashMinor: cash, dataCompleteness: completeness,
            // 情景推演只从已验证视图算（C-45）；这里给一份干净视图
            verifiedView: completeness == .complete
                ? VerifiedLedgerView(
                    accounts: [account], transactions: [], events: [],
                    categories: [], beneficiaryTags: [],
                    ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
                    integrity: .clean
                )
                : nil
        )
    }

    private func scenarioTool(_ snapshot: AgentSnapshot) -> AgentTool {
        let tools = AgentTools.registry(for: snapshot)
        return tools.first { $0.name == "calculate_scenario" }!
    }

    /// 数据不完整（blocked）→ 工具不给数字，只说明原因。
    func testScenarioToolRefusesWhenDataIsIncomplete() throws {
        let tool = scenarioTool(snapshot(completeness: .unknown, cash: nil))
        let output = tool.handler(["amount_yuan": "100"])
        XCTAssertTrue(output.contains("\"available\":false"), "不完整数据不该给推演数字：\(output)")
        XCTAssertTrue(output.contains("不完整"), output)
    }

    /// 数据完整 → 推演起点用快照现金（而不是自己用期初+本月净流算）。
    func testScenarioToolUsesSnapshotCash() throws {
        let tool = scenarioTool(snapshot(completeness: .complete, cash: 1_000_000))
        // 每月多花 ¥1（delta != 0 才会真正推演）
        let output = tool.handler(["amount_yuan": "1"])
        XCTAssertTrue(output.contains("now_end_minor"), "应当返回推演结果：\(output)")

        func intValue(_ key: String) -> Int64? {
            guard let range = output.range(of: "\"\(key)\":") else { return nil }
            let rest = output[range.upperBound...]
            let digits = rest.prefix { $0 == "-" || $0.isNumber }
            return Int64(digits)
        }
        let nowEnd = try XCTUnwrap(intValue("now_end_minor"))
        // 快照现金 1,000,000 minor（¥10,000）；旧口径会用期初 100,000（¥1,000）
        XCTAssertGreaterThan(nowEnd, 500_000, "推演起点必须是快照现金，不是期初余额：\(output)")
    }
}

/// P1-4：AgentTurn 必须暴露工具**输出**（留痕要"拿到什么"，不只是"调了什么"）。
final class AgentTurnToolResultExposureTests: XCTestCase {
    func testToolOutputsAreExposedOnTurn() async {
        final class FakePlanner: AgentPlanner {
            func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
                [ToolCall(tool: "echo", arguments: ["v": "1"])]
            }
            func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
                "答案不带数字"
            }
        }
        let tool = AgentTool(name: "echo", description: "回显", arguments: ["v"]) { args in
            "{\"echoed\":\"\(args["v"] ?? "")\"}"
        }
        let turn = await AgentLoop.run(
            question: "测试", availableTools: [tool], planner: FakePlanner(), maxCalls: 1
        )
        XCTAssertEqual(turn.toolResults.count, 1)
        XCTAssertEqual(turn.toolResults.first?.call.tool, "echo")
        XCTAssertTrue(turn.toolResults.first?.output.contains("echoed") == true)
    }
}
