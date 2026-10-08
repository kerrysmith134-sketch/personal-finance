import Foundation
import CryptoKit
import YuzhangDomain
import YuzhangShared

// RecordingLLMGateway：审计装饰器（docs/04 §1）——
// 包住任意 LLMGateway，把每次调用作为 AIRun 落库（模型/版本/Prompt 版本/输入输出哈希/状态）。
// 落库失败不影响主流程（审计是尽力而为，记账优先，INV-18）。

public final class RecordingLLMGateway: LLMGateway, @unchecked Sendable {
    private let inner: any LLMGateway
    private let recorder: any AIRunRecordingPort
    private let agent: String

    public init(inner: any LLMGateway, recorder: any AIRunRecordingPort, agent: String = "TransactionAgent") {
        self.inner = inner
        self.recorder = recorder
        self.agent = agent
    }

    public func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        let startedAt = Date()
        let inputHash = Self.hash(request.userContent)
        var run = AIRun(
            agent: agent,
            model: "\(request.model.provider)/\(request.model.model)",
            modelVersion: request.model.version,
            promptVersion: request.promptVersion,
            schemaVersion: request.schemaVersion,
            inputHash: inputHash,
            status: .running,
            startedAt: startedAt
        )
        try? await recorder.recordAIRun(run)
        do {
            let result = try await inner.generate(request: request)
            run = AIRun(
                id: run.id, agent: run.agent, model: run.model, modelVersion: run.modelVersion,
                promptVersion: run.promptVersion, schemaVersion: run.schemaVersion,
                inputHash: inputHash, outputHash: Self.hash(String(describing: result)),
                status: .completed, startedAt: startedAt, completedAt: Date()
            )
            try? await recorder.recordAIRun(run)
            return result
        } catch {
            run = AIRun(
                id: run.id, agent: run.agent, model: run.model, modelVersion: run.modelVersion,
                promptVersion: run.promptVersion, schemaVersion: run.schemaVersion,
                inputHash: inputHash,
                status: .failed, error: String(describing: error),
                startedAt: startedAt, completedAt: Date()
            )
            try? await recorder.recordAIRun(run)
            throw error
        }
    }

    static func hash(_ text: String) -> String {
        "sha256:" + SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

}
