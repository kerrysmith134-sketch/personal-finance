import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
import YuzhangShared

// Apple Foundation Models 端侧 Provider（升级 1，docs/09 升级路线）：
// iOS 26+ 免费/私有/离线的端侧 LLM——三层路由的中间层（本地规则 → 端侧 FM → 云端）。
// 老系统/不可用设备 → providerUnavailable，由上层回落云端（INV-18）。

public final class FoundationModelsProvider: LLMGateway, @unchecked Sendable {
    /// 可用性注入（测试用）；生产默认探测系统模型。
    private let availabilityProbe: () -> Bool

    public init(availabilityProbe: (() -> Bool)? = nil) {
        self.availabilityProbe = availabilityProbe ?? { Self.systemModelAvailable() }
    }

    /// 端侧模型的上下文窗口（token）。**设备相关**：OS 26 与 M1/M2 级机器是 4,096，
    /// OS 27 + M3 以后 + 12GB 才 8,192。读不到就返回 nil，由 `AgentContextBudget`
    /// 按最保守的窗口兜底——绝不用一个乐观的常数把窗口撑爆。
    public static func contextTokens() -> Int? {
        // `contextSize` 是较新 SDK 才有的属性：CI 的 Xcode 26.3 工具链（Swift 6.3 及更早）
        // 里不存在 → 用编译器版本守卫。读不到就是 nil，由 `AgentContextBudget`
        // 按最保守窗口（4,096）兜底，行为不变。
        #if canImport(FoundationModels) && swift(>=6.4)
        if #available(iOS 26, macOS 26, *) {
            return SystemLanguageModel.default.contextSize
        }
        #endif
        return nil
    }

    #if canImport(FoundationModels)
    private static func systemModelAvailable() -> Bool {
        if #available(iOS 26, macOS 26, *) {
            return SystemLanguageModel.default.availability == .available
        }
        return false
    }
    #else
    private static func systemModelAvailable() -> Bool { false }
    #endif

    public func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        guard availabilityProbe() else { throw LLMGatewayError.providerUnavailable }

        #if canImport(FoundationModels)
        if #available(iOS 26, macOS 26, *) {
            return try await generateWithFoundationModels(request: request)
        }
        #endif
        throw LLMGatewayError.providerUnavailable
    }

    #if canImport(FoundationModels)
    @available(iOS 26, macOS 26, *)
    private func generateWithFoundationModels<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        // 当前网关仅承载交易抽取载荷（其余 T 走云端 Provider）
        guard T.self == LLMExtractionResponse.self else {
            throw LLMGatewayError.schemaViolation("FoundationModels Provider 仅支持交易抽取载荷")
        }
        let session = LanguageModelSession()
        let response = try await session.respond(to: request.userContent, generating: FMExtraction.self)
        let guided = response.content
        let payload = LLMExtractionResponse(
            amountMinor: guided.amountMinor > 0 ? Int64(guided.amountMinor) : nil,
            currency: guided.currency.isEmpty ? nil : guided.currency,
            merchant: guided.merchant.isEmpty ? nil : guided.merchant,
            category: guided.category.isEmpty ? nil : guided.category,
            type: guided.transactionType.isEmpty ? nil : guided.transactionType,
            note: guided.note.isEmpty ? nil : guided.note,
            confidence: 0.8
        )
        // 强类型 → JSON → 目标 T（@Generable 结构与 Codable 载荷字段一一对应）
        let data = try JSONEncoder().encode(payload)
        return try JSONDecoder().decode(T.self, from: data)
    }
    #endif
}

#if canImport(FoundationModels)
@available(iOS 26, macOS 26, *)
@Generable
struct FMExtraction {
    @Guide(description: "金额，单位为分（minor units），未知填 0")
    var amountMinor: Int
    @Guide(description: "ISO 4217 币种，如 CNY/USD，未知填空串")
    var currency: String
    @Guide(description: "商户名或消费内容，未知填空串")
    var merchant: String
    @Guide(description: "分类，未知填空串")
    var category: String
    @Guide(description: "expense/income/transfer/refund，未知填空串")
    var transactionType: String
    @Guide(description: "AA/折扣等特殊语义，无则空串")
    var note: String
}
#endif
