import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// TransactionAgent（docs/04 §3，5 个冻结 Agent 之一）：
// 不是让 LLM 生成交易，而是受约束的 Resolution Pipeline。
// 本地规则引擎优先；置信度不足且用户开启云端时，LLM 只做「语义补全」——
// 它填的任何字段都会再经过确定性 Resolver 校验，且永不直接写 Ledger（INV-02/03）。
// 云端不可用 → 静默回落本地结果（INV-18：AI 死了记账不能死）。

public struct LLMExtractionResponse: Codable, Sendable {
    public let amountMinor: Int64?
    public let currency: String?
    public let merchant: String?
    public let category: String?
    public let type: String?
    public let note: String?
    public let confidence: Double?

    public init(
        amountMinor: Int64? = nil, currency: String? = nil, merchant: String? = nil,
        category: String? = nil, type: String? = nil, note: String? = nil, confidence: Double? = nil
    ) {
        self.amountMinor = amountMinor
        self.currency = currency
        self.merchant = merchant
        self.category = category
        self.type = type
        self.note = note
        self.confidence = confidence
    }
}

public final class TransactionAgent: Sendable {
    public let gateway: (any LLMGateway)?
    /// 端侧中间层（Apple Foundation Models）：免费/离线/私有，先于云端尝试（docs/09 升级 1）
    public let onDeviceGateway: (any LLMGateway)?
    public let config: NLParserConfig

    public static let promptVersion = "tx-extract-v1"
    public static let schemaVersion = "extraction-1"

    public init(gateway: (any LLMGateway)?, config: NLParserConfig = .standard, onDeviceGateway: (any LLMGateway)? = nil) {
        self.gateway = gateway
        self.config = config
        self.onDeviceGateway = onDeviceGateway
    }

    /// 三层路由（冻结：本地规则 → 端侧 FM → 云端）：
    /// 任一层返回即合并；全部不可用 → 本地结果兜底（INV-18）。
    public func extract(_ rawInput: String) async -> TransactionExtraction {
        let local = ChineseRuleParser.parse(rawInput, config: config)
        guard local.needsCloudCompletion else { return local.extraction }

        for tier in [(onDeviceGateway, "on-device"), (gateway, "cloud")] {
            guard let tierGateway = tier.0 else { continue }
            let request = StructuredLLMRequest<LLMExtractionResponse>(
                promptVersion: Self.promptVersion,
                schemaVersion: Self.schemaVersion,
                systemPrompt: Self.systemPrompt,
                userContent: rawInput,
                model: ModelDescriptor(provider: tier.1, model: "router", version: nil),
                maxTokens: 512
            )
            do {
                let response = try await tierGateway.generate(request: request)
                return Self.merge(local: local.extraction, cloud: response, config: config)
            } catch {
                YuzhangLog.info("\(tier.1) 层补全失败，降级: \(error)")
            }
        }
        return local.extraction
    }

    /// 合并策略（冻结）：LLM 只填本地为 nil 的字段；类型必须能映射到枚举，否则丢弃。
    /// 币种不合法丢弃；金额负数丢弃。最终置信度 = max(本地, 云端×0.9)。
    static func merge(local: TransactionExtraction, cloud: LLMExtractionResponse, config: NLParserConfig) -> TransactionExtraction {
        var merged = local

        if merged.amount == nil, let minor = cloud.amountMinor, minor > 0 {
            let currency = cloud.currency.flatMap(CurrencyCode.init(rawValue:)) ?? config.defaultCurrency
            merged.amount = MoneyCandidate(minorUnits: minor, currency: currency, confidence: FieldConfidence(0.8))
        }
        if merged.merchant == nil, let merchant = cloud.merchant, !merchant.isEmpty {
            merged.merchant = String(merchant.prefix(24))
        }
        if merged.category == nil, let category = cloud.category, !category.isEmpty {
            merged.category = String(category.prefix(12))
        }
        if merged.type == nil, let typeRaw = cloud.type, let type = TransactionType(rawValue: typeRaw) {
            merged.type = type
        }
        if merged.note == nil, let note = cloud.note, !note.isEmpty {
            merged.note = String(note.prefix(60))
        }
        let cloudConfidence = (cloud.confidence ?? 0) * 0.9
        merged.confidence = FieldConfidence(max(local.confidence.value, min(cloudConfidence, 0.95)))
        return merged
    }

    static let systemPrompt = """
    你是记账解析助手。从用户输入提取交易信息，只输出 JSON：
    {"amountMinor": 整数(分为单位,未知填null), "currency": "ISO4217或null",
     "merchant": "商户名或消费内容或null", "category": "从用户分类中选或null",
     "type": "expense|income|transfer|refund或null", "note": "AA/折扣等特殊语义或null",
     "confidence": 0到1的小数}
    规则：不要编造未知字段；日期不要解析（由系统处理）；只输出 JSON，不要解释。
    """
}
