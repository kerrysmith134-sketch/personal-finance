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
    /// 实际配置的模型名（如 `deepseek-chat`、`mimo-v2.5`）。
    ///
    /// 为什么必须由外面传进来：调用点只写得出协议族（`openai-compatible`），
    /// 它**不知道**用户配的是哪个模型（那在 `OpenAICompatibleConfig` 里）。
    /// 此前审计里 `ai_runs.model` 恒为 `*/router`，于是出了问题没人能回答
    /// "这条回答到底是哪个模型产出的"——审计链最关键的一问。
    private let modelName: String?
    /// 当前 Agent 运行 ID 的提供者（线程安全由调用方保证）。
    /// 为什么用闭包而不是构造参数：gateway 在启动时创建、被多次运行复用，
    /// 而"这次调用属于哪次运行"只有调度方知道。
    private let agentRunIDProvider: @Sendable () -> UUID?

    public init(
        inner: any LLMGateway, recorder: any AIRunRecordingPort,
        agent: String = "TransactionAgent", modelName: String? = nil,
        agentRunIDProvider: @escaping @Sendable () -> UUID? = { nil }
    ) {
        self.inner = inner
        self.recorder = recorder
        self.agent = agent
        self.modelName = modelName
        self.agentRunIDProvider = agentRunIDProvider
    }

    /// 审计里显示的模型标识：优先真实模型名，否则退回"provider/model"。
    var auditedModel: String {
        if let modelName, !modelName.isEmpty {
            return "\(openAICompatibleProviderName)/\(modelName)"
        }
        return "\(openAICompatibleProviderName)/router"
    }

    public func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        let startedAt = Date()
        let inputHash = Self.hash(request.userContent)
        var run = AIRun(
            agent: agent,
            model: auditedModel,
            modelVersion: request.model.version,
            promptVersion: request.promptVersion,
            schemaVersion: request.schemaVersion,
            inputHash: inputHash,
            status: .running,
            startedAt: startedAt,
            agentRunID: agentRunIDProvider()
        )
        await Self.record(run, recorder: recorder)
        do {
            let result = try await inner.generate(request: request)
            run = AIRun(
                id: run.id, agent: run.agent, model: run.model, modelVersion: run.modelVersion,
                promptVersion: run.promptVersion, schemaVersion: run.schemaVersion,
                inputHash: inputHash, outputHash: Self.hash(String(describing: result)),
                status: .completed, startedAt: startedAt, completedAt: Date(),
                agentRunID: agentRunIDProvider()
            )
            await Self.record(run, recorder: recorder)
            return result
        } catch {
            run = AIRun(
                id: run.id, agent: run.agent, model: run.model, modelVersion: run.modelVersion,
                promptVersion: run.promptVersion, schemaVersion: run.schemaVersion,
                inputHash: inputHash,
                // 审计字段给人看：走 `description`（中文短句），不漏英文枚举名；
                // 技术载荷（decode 细节/原始文本）只进日志（`String(reflecting:)`）。
                status: .failed, error: String(describing: error),
                startedAt: startedAt, completedAt: Date(),
                agentRunID: agentRunIDProvider()
            )
            await Self.record(run, recorder: recorder)
            throw error
        }
    }

    static func hash(_ text: String) -> String {
        "sha256:" + SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }


    /// 运行记录落库：失败不能打断 AI 调用，但**必须留痕**——「AI 运行记录」页少一条，
    /// 表现为"这次调用没发生过"，排查时无从下手（此前 try? 静默）。
    private static func record(_ run: AIRun, recorder: any AIRunRecordingPort) async {
        do {
            try await recorder.recordAIRun(run)
        } catch {
            YuzhangLog.warning("AI 运行记录落库失败（\(run.agent) \(run.status)，本次调用将不在运行记录里）：\(error)")
        }
    }
}
