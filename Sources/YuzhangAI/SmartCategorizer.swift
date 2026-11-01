import Foundation

// 云端智能分类（2026-10-19 用户拍板：AI 功能默认由云端 LLM 承载，用户自配 LLM；
// 本地规则降为离线回落）。
//
// 设计与 ReceiptInterpreter 同一哲学——**LLM 做选择题，不做生成题**：
//   类目名单由本机给出（App 里真实存在的分类），LLM 只能从名单里选，
//   返回的类目名必须与本机名单**逐字一致**，否则整条丢弃——
//   模型幻觉出一个"美食"或"餐饮-夜宵"都进不了账本（类目是外键）。
// 本地规则（402 词词表 + 学习闭环）仍是离线回落与首猜来源：云端给的是
// "第二意见 + 置信度"，不是从零开始的分类。

/// 一次分类猜测。置信度 0~1，由模型自报——只用于**排序与门槛**，
/// 不落库（confidence 属于 inference 不属于 fact，docs/02 §4）。
public struct CategoryGuess: Sendable, Equatable, Codable {
    public let name: String
    public let confidence: Double

    public init(name: String, confidence: Double) {
        self.name = name
        self.confidence = confidence
    }
}

/// 云端分类结果：最多两个候选（Copilot 范式：主猜测 + 备选置顶），降序。
public struct SmartCategorization: Sendable, Equatable, Codable {
    public let guesses: [CategoryGuess]
    public let reason: String?

    public var top: CategoryGuess? { guesses.first }
    public var second: CategoryGuess? { guesses.count > 1 ? guesses[1] : nil }

    init(guesses: [CategoryGuess], reason: String?) {
        self.guesses = guesses
        self.reason = reason
    }
}

public enum SmartCategorizerError: Error, Equatable {
    case emptyCategoryList
    /// 模型返回的类目没有一个在名单里（幻觉）→ 调用方回落本地规则
    case noVerbatimMatch
    case schemaViolation(String)
}

public struct SmartCategorizer: Sendable {
    /// 置信度门槛：低于它不覆盖本地规则的分类（只作为备选展示）。
    /// 与 Copilot 的"不确定就不套用"同一范式。
    public static let adoptThreshold: Double = 0.75

    /// **自动采纳**门槛：达到它就**直接归类**，不再要求用户在确认卡上点一下。
    ///
    /// 为什么要与 `adoptThreshold` 分开：两者语义不同——前者是"值不值得摆给用户看"，
    /// 后者是"能不能替用户直接定"。只有 0.75 一条线时，每一笔都要人手点「采纳」，
    /// 体感上等于没有 AI（用户 2026-11-01 原话："把 AI 去掉好像也没什么差别"）。
    /// 仍然可撤销：确认卡上分类可改，改了进学习闭环。
    public static let autoAdoptThreshold: Double = 0.85

    private let gateway: any LLMGateway

    public init(gateway: any LLMGateway) {
        self.gateway = gateway
    }

    /// 让模型从本机类目名单里选最可能的 1–2 个。
    /// - Parameters:
    ///   - text: 记账原话或其分段（"午饭 30"）；含金额也无妨，模型自行忽略。
    ///   - categories: 本机**真实存在**的分类名（App 层从 categories 取）。
    ///   - ruleHint: 本地规则的判定（若已命中），提示模型——规则正确时它应认同，
    ///     规则可疑时（多用途词）它提供第二意见。
    public func categorize(
        text: String,
        categories: [String],
        ruleHint: String?
    ) async throws -> SmartCategorization {
        guard !categories.isEmpty else { throw SmartCategorizerError.emptyCategoryList }
        let system = """
        你是记账分类器。给你一句记账描述和本机现有的分类名单，选出最可能的 1-2 个分类。
        只输出 JSON：{"guesses":[{"name":"分类名","confidence":0.0}],"reason":"一句话理由"}
        规则：name 必须从名单里**逐字**选（不要改写、不要自创）；最多 2 个、按可能性降序；
        confidence 是 0-1 的自报把握。不在名单里选 = 无效。
        """
        var user = "分类名单（只许从这里**逐字**选，不要改写、不要自创）：\(categories.joined(separator: "、"))\n记账描述：\(text)"
        if let ruleHint { user += "\n（本机规则初步判为：\(ruleHint)，若同意请把它列为第一猜测）" }

        let response: SmartCategorization = try await gateway.generate(request: StructuredLLMRequest(
            promptVersion: "smart-categorize-1",
            schemaVersion: "category-guess-1",
            systemPrompt: system,
            userContent: user,
            model: ModelDescriptor(provider: "gateway", model: "router", version: nil),
            maxTokens: 300
        ))

        // 防火墙：只保留**逐字**出现在本机名单里的猜测（幻觉类目整条丢弃）
        let allowed = Set(categories)
        let verified = response.guesses
            .filter { allowed.contains($0.name) }
            .sorted { $0.confidence > $1.confidence }
        guard !verified.isEmpty else { throw SmartCategorizerError.noVerbatimMatch }
        return SmartCategorization(
            guesses: Array(verified.prefix(2)),
            reason: response.reason
        )
    }

    // MARK: - 批量（一句话记多笔时只调一次模型）

    /// 批量结果的一行。`index` 与输入顺序一一对应（从 1 开始，便于模型数数）。
    public struct BatchResult: Codable, Sendable, Equatable {
        public let index: Int
        public let guesses: [CategoryGuess]
        public let reason: String?
    }

    struct BatchResponse: Codable {
        let results: [BatchResult]
    }

    /// 一次调用给多句话分类。
    ///
    /// 为什么要批量：免费额度 rpm=10，"一句话记五笔"若逐条调用会瞬间打满额度，
    /// 后面的记账就开始静默回落规则——用户看到的是"AI 时灵时不灵"。
    /// 批量后一次请求覆盖整批，额度只花 1 次。
    ///
    /// 返回与 `texts` 等长的数组；模型漏答/答飞的条目返回空猜测（调用方回落规则）。
    public func categorizeBatch(
        texts: [String],
        ruleHints: [String?],
        categories: [String]
    ) async throws -> [SmartCategorization] {
        guard !categories.isEmpty else { throw SmartCategorizerError.emptyCategoryList }
        guard !texts.isEmpty else { return [] }

        let system = """
        你是记账分类器。给你若干条记账描述（编号 1…N）和本机现有的分类名单。
        为**每一条**选出最可能的 1-2 个分类。
        只输出 JSON：{"results":[{"index":1,"guesses":[{"name":"分类名","confidence":0.0}],"reason":"一句话理由"}]}
        规则：name 必须从名单里**逐字**选（不要改写、不要自创）；每条最多 2 个、按可能性降序；
        confidence 是 0-1 的自报把握；必须覆盖全部编号；不在名单里选 = 无效。
        """
        var user = "分类名单（只许从这里**逐字**选）：\(categories.joined(separator: "、"))\n"
        for (offset, text) in texts.enumerated() {
            let hint = offset < ruleHints.count ? ruleHints[offset] : nil
            user += "\n\(offset + 1). \(text)"
            if let hint { user += "（本机规则初步判为：\(hint)）" }
        }

        let response: BatchResponse = try await gateway.generate(request: StructuredLLMRequest(
            promptVersion: "smart-categorize-batch-1",
            schemaVersion: "category-guess-batch-1",
            systemPrompt: system,
            userContent: user,
            model: ModelDescriptor(provider: "gateway", model: "router", version: nil),
            maxTokens: 300 + 120 * texts.count
        ))

        let allowed = Set(categories)
        var byIndex: [Int: SmartCategorization] = [:]
        for item in response.results {
            // 防火墙：同样只保留逐字命中本机名单的猜测
            let verified = item.guesses
                .filter { allowed.contains($0.name) }
                .sorted { $0.confidence > $1.confidence }
            byIndex[item.index] = SmartCategorization(
                guesses: Array(verified.prefix(2)), reason: item.reason
            )
        }
        return texts.indices.map { byIndex[$0 + 1] ?? SmartCategorization(guesses: [], reason: nil) }
    }

    /// 便捷判定：云端主猜测是否应当**覆盖**本地规则的分类。
    /// 覆盖条件：置信度达门槛，且与规则判定不同（相同就不用折腾）。
    public static func shouldAdopt(_ categorization: SmartCategorization, ruleCategory: String?) -> Bool {
        guard let top = categorization.top, top.confidence >= adoptThreshold else { return false }
        return ruleCategory == nil || top.name != ruleCategory
    }

    /// 云端主猜测应当如何落地。抽成纯函数是为了让"AI 到底动不动账本"这条规则可测：
    /// 埋在 ViewModel 里的分支，测试只能靠猜。
    ///
    /// - `.auto`：直接定（AI 进入记账闭环，用户不必每笔点确认）
    /// - `.suggest`：摆一行「AI 建议改为 X」，等人点头
    /// - `.none`：不动（与规则一致，或把握不足）
    public enum Adoption: Equatable, Sendable {
        case auto
        case suggest
        case none
    }

    public static func adoption(confidence: Double, topName: String, ruleCategory: String?) -> Adoption {
        // 与规则判得一样就不折腾：即使模型很自信，也没有"改进"可言。
        if let ruleCategory, ruleCategory == topName { return .none }
        if confidence >= autoAdoptThreshold { return .auto }
        if confidence >= adoptThreshold { return .suggest }
        return .none
    }
}
