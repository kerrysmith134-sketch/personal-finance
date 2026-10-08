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
    case schemaViolation(String)
    case providerUnavailable
    case refusal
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
