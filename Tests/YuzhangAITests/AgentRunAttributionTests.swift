import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangAI

/// ai_runs ↔ agent_runs 打通：模型调用要能归属到具体一次 Agent 运行。
final class AgentRunAttributionTests: XCTestCase {
    private final class CapturingRecorder: AIRunRecordingPort, @unchecked Sendable {
        var runs: [AIRun] = []
        func recordAIRun(_ run: AIRun) async throws { runs.append(run) }
    }

    private final class EchoGateway: LLMGateway {
        func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
            throw LLMGatewayError.providerUnavailable
        }
    }

    func testGatewayAttributesRunsToCurrentAgentRun() async throws {
        let recorder = CapturingRecorder()
        let runID = UUID()
        let gateway = RecordingLLMGateway(
            inner: EchoGateway(), recorder: recorder, agent: "AskAgent",
            modelName: "test-model",
            agentRunIDProvider: { runID }
        )
        let request = StructuredLLMRequest<ProbeOutput>(
            promptVersion: "p1", schemaVersion: "s1",
            systemPrompt: "sys", userContent: "hi",
            model: ModelDescriptor(provider: "test", model: "test-model", version: "v1")
        )
        _ = try? await gateway.generate(request: request)

        XCTAssertFalse(recorder.runs.isEmpty)
        XCTAssertTrue(recorder.runs.allSatisfy { $0.agentRunID == runID },
                      "模型调用必须带上当前 Agent 运行 ID")
        XCTAssertTrue(recorder.runs.contains { $0.status == .failed }, "失败也要留痕并带归属")
    }

    /// 没有运行上下文时（例如后台预热调用）归属为空——不能乱指。
    func testNoRunContextMeansNoAttribution() async throws {
        let recorder = CapturingRecorder()
        let gateway = RecordingLLMGateway(inner: EchoGateway(), recorder: recorder, modelName: "m")
        let request = StructuredLLMRequest<ProbeOutput>(
            promptVersion: "p1", schemaVersion: "s1",
            systemPrompt: "sys", userContent: "hi",
            model: ModelDescriptor(provider: "test", model: "test-model", version: "v1")
        )
        _ = try? await gateway.generate(request: request)
        XCTAssertTrue(recorder.runs.allSatisfy { $0.agentRunID == nil })
    }
}

struct ProbeOutput: Decodable, Sendable { let text: String }
