import Foundation
import os
import YuzhangDomain
import YuzhangTrust

// AI 包核心契约（docs/04）。LLM 只做语言理解/解释，永不产生金融真值（INV-02）、
// 永不直接写 Ledger（INV-03）。Provider 可换（「不冻结」清单项）。

public struct ModelDescriptor: Hashable, Codable, Sendable {
    public let provider: String
    public let model: String
    public let version: String?

    public init(provider: String, model: String, version: String? = nil) {
        self.provider = provider
        self.model = model
        self.version = version
    }
}

/// OpenAI 兼容通道（云端）在审计里显示的 provider 名。
///
/// 为什么单独抽出来：审计链此前把所有云端调用都记成 `gateway/router`，
/// **完全看不出是哪个模型产出的**——出问题时无法回答"这条回答来自哪个模型"。
/// 各家同用一个客户端，所以 provider 名按协议族记，真实模型名由
/// `RecordingLLMGateway` 从配置里补上（见 `RecordingLLMGateway.modelName`）。
public let openAICompatibleProviderName = "openai-compatible"

public struct StructuredLLMRequest<T: Decodable & Sendable>: Sendable {
    public let promptVersion: String
    public let schemaVersion: String
    public let systemPrompt: String
    public let userContent: String
    public let model: ModelDescriptor
    public let maxTokens: Int

    public init(
        promptVersion: String,
        schemaVersion: String,
        systemPrompt: String,
        userContent: String,
        model: ModelDescriptor,
        maxTokens: Int = 2048
    ) {
        self.promptVersion = promptVersion
        self.schemaVersion = schemaVersion
        self.systemPrompt = systemPrompt
        self.userContent = userContent
        self.model = model
        self.maxTokens = maxTokens
    }
}

public enum LLMGatewayError: Error, Sendable {
    /// 模型给了内容，但结构不符合我们的 schema（提示词/schema 问题 → 重试通常无用）。
    case schemaViolation(String)
    /// 传输层/信封层坏掉，或 content 为空（截断、服务端异常）→ **值得重试**。
    ///
    /// 与 `schemaViolation` 分开的理由：这两类失败的"该不该重试"结论相反。
    /// 早先把空 content 当成 `refusal`（模型拒绝），于是这种**随机**故障永不重试。
    case malformedResponse(String)
    case providerUnavailable
    /// 服务端返回了非 2xx，且状态码对我们有意义（401 Key 错 / 404 地址错 / 429 限流）。
    ///
    /// 为什么要带状态码：`providerUnavailable` 把"Key 过期"和"限流"说成了同一句话，
    /// 排查时只能靠猜（我因此误判过一轮：后台刷新一直失败，其实是 Keychain 里的旧 Key）。
    case httpFailure(status: Int)
    /// 模型明确拒绝回答（重试无用）。
    case refusal

    /// 是否值得重试：限流与 5xx 可重试，鉴权/地址错误重试没有意义。
    public var isRetryable: Bool {
        switch self {
        case .httpFailure(let status):
            return status == 429 || (500..<600).contains(status)
        case .providerUnavailable, .malformedResponse:
            return true
        case .schemaViolation, .refusal:
            return false
        }
    }
}

/// Schema-first：响应必须是强类型结构，禁止裸 String 进业务（docs/04 §1）。
public protocol LLMGateway: Sendable {
    func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T
}

/// 测试与离线降级（INV-18）使用：固定映射，模型随机性绝不进入测试不确定性。
public final class MockLLMGateway: LLMGateway, @unchecked Sendable {
    private typealias Handler = @Sendable (String) -> Any?
    private let handlers = OSAllocatedUnfairLock<[Handler]>(initialState: [])

    public init() {}

    public func register<T: Decodable & Sendable>(
        type: T.Type,
        _ handler: @escaping @Sendable (String) -> T?
    ) {
        handlers.withLock { $0.append { content in handler(content) } }
    }

    public func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        let current = handlers.withLock { $0 }
        for handler in current.reversed() {
            if let result = handler(request.userContent) as? T { return result }
        }
        throw LLMGatewayError.providerUnavailable
    }
}

// P0 Tool 契约（docs/04 §4）：13 个冻结工具，LLM 不能自定权限。
public enum ToolCapability: String, Codable, Sendable {
    case readLedger
    case readState
    case readMemory
    case readForecast
    case createTransactionDraft
    case createScenario
    case createGoal
    case prepareAction
}

public enum SideEffectLevel: String, Codable, Sendable {
    case none
    case localReversible
    case localStateChange
    case requiresConfirmation
}

public struct ToolDescriptor: Sendable {
    public let name: String
    public let capability: ToolCapability
    public let riskLevel: RiskLevel
    public let sideEffect: SideEffectLevel
    public let timeout: Duration

    public init(
        name: String,
        capability: ToolCapability,
        riskLevel: RiskLevel,
        sideEffect: SideEffectLevel,
        timeout: Duration = .seconds(10)
    ) {
        self.name = name
        self.capability = capability
        self.riskLevel = riskLevel
        self.sideEffect = sideEffect
        self.timeout = timeout
    }
}

public protocol FinancialTool: Sendable {
    var descriptor: ToolDescriptor { get }
}

/// CreateTransactionDraft 是 LLM 与 Ledger 之间唯一的写路径入口（产出 Draft，不是 Transaction）。
public struct CreateTransactionDraftTool: FinancialTool {
    public let descriptor = ToolDescriptor(
        name: "CreateTransactionDraft",
        capability: .createTransactionDraft,
        riskLevel: .r1,
        sideEffect: .localReversible
    )

    public init() {}
}
