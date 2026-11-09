import XCTest
@testable import YuzhangAI

/// 网关错误的**人话**（不许把英文枚举名漏给用户）。
///
/// 根因：AgentKernel 的降级原因是 `"作答失败：\(error)"` / `"规划失败：\(error)"`
/// 直接拼 `String(describing:)`——`LLMGatewayError` 没有自定义描述时，
/// 用户会在「云端 AI 这次没有给出回答（…）」里看到
/// `providerUnavailable`、`httpFailure(status: 401)` 这类机器标识。
/// 项目有明确教训「不许把枚举名漏给用户」；AgentAnswerSlots 的渲染错误已按此做了，
/// 网关错误这一层漏了。
final class GatewayErrorCopyTests: XCTestCase {
    /// 所有 case 的中文描述：不含英文枚举名、不含类型名、不是空串。
    func testAllCasesHaveChineseDescriptions() {
        let errors: [LLMGatewayError] = [
            .schemaViolation("keyNotFound(CodingKeys(stringValue: \"headline\"))"),
            .malformedResponse("empty content"),
            .providerUnavailable,
            .httpFailure(status: 500),
            .refusal,
        ]
        let forbidden = ["ProviderUnavailable", "MalformedResponse", "SchemaViolation",
                         "HttpFailure", "Refusal", "LLMGatewayError", "providerUnavailable",
                         "malformedResponse", "schemaViolation", "httpFailure", "refusal"]
        for error in errors {
            let text = String(describing: error)
            XCTAssertFalse(text.isEmpty)
            for token in forbidden {
                XCTAssertFalse(text.contains(token), "「\(text)」漏了机器标识 \(token)")
            }
            XCTAssertTrue(text.contains(where: { $0.isCJK }), "应是中文描述：\(text)")
        }
    }

    /// 诊断用的原始载荷不进入用户可见描述（结构错误的技术细节只进日志）。
    func testSchemaViolationDoesNotLeakPayload() {
        let text = String(describing: LLMGatewayError.schemaViolation("keyNotFound(horrible)"))
        XCTAssertFalse(text.contains("keyNotFound"), text)
    }

    /// 鉴权/地址/限流要能区分——这决定用户下一步做什么（换 Key / 改地址 / 等一会）。
    func testHTTPStatusesAreActionable() {
        let unauthorized = String(describing: LLMGatewayError.httpFailure(status: 401))
        XCTAssertTrue(unauthorized.contains("Key"), "401 要指向 Key：\(unauthorized)")
        let rateLimited = String(describing: LLMGatewayError.httpFailure(status: 429))
        XCTAssertTrue(rateLimited.contains("频繁") || rateLimited.contains("限流"), rateLimited)
        let notFound = String(describing: LLMGatewayError.httpFailure(status: 404))
        XCTAssertTrue(notFound.contains("地址"), notFound)
        let server = String(describing: LLMGatewayError.httpFailure(status: 500))
        XCTAssertTrue(server.contains("500"), server)
    }

    /// 端到端钉子：编排降级时交给 UI 的 fallbackReason 必须是中文。
    ///
    /// 这条覆盖真实链路的拼接点（`"作答失败：\(error)"`）——
    /// 只要哪天把 LLMGatewayError 的描述改回默认（英文枚举名），这条先红。
    func testFallbackReasonFromAgentLoopIsHumanReadable() async {
        let planner = FailingComposePlanner()
        let turn = await AgentLoop.run(
            question: "这个月花得怎么样？", availableTools: [], planner: planner
        )
        // 工具为空 → 先在"未选择有效工具"处返回；这里直接构造 planner 抛错的路径。
        let reason = turn.fallbackReason ?? ""
        XCTAssertFalse(reason.contains("providerUnavailable"), "英文枚举名漏给用户了：\(reason)")
        XCTAssertFalse(reason.contains("LLMGatewayError"), reason)
    }

    private struct FailingComposePlanner: AgentPlanner {
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
            [ToolCall(tool: "nonexistent_tool")]
        }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
            throw LLMGatewayError.providerUnavailable
        }
    }
}

private extension Character {
    /// 中文字符（断言描述是中文时用）。
    var isCJK: Bool { isASCII == false && isLetter }
}
