import Foundation
import YuzhangFinance

// 每日洞察（reasoning pass）：让 AI **自己判断**今天最值得说的一件事，
// 而不是"超过阈值就弹一条固定模板"。
//
// 边界（与 AgentKernel 同一套纪律）：
//   · 数字只来自 `InsightFacts`（确定性引擎算好的事实包），模型不许自己算；
//   · 输出里的每个数字都必须逐字出现在事实包里（`InsightFirewall`）；
//   · 证据编号必须是事实包真实存在的编号；
//   · 任何失败 → 返回 nil，调用方回落到 BriefEngine 的确定性简报（INV-18）。
// 也就是说：AI 决定**说什么、怎么说**，不决定**数字是多少**。

public struct DailyInsight: Codable, Sendable, Equatable {
    /// 主题标签：spending / forecast / goal / subscription / anomaly / none
    public let topic: String
    public let headline: String
    public let detail: String
    /// 引用的事实编号（S1、S2…）。
    public let evidenceIDs: [String]

    public init(topic: String, headline: String, detail: String, evidenceIDs: [String]) {
        self.topic = topic
        self.headline = headline
        self.detail = detail
        self.evidenceIDs = evidenceIDs
    }

    public var isNothing: Bool { topic == "none" }
}

public enum DailyInsightError: Error, Equatable {
    /// 模型编了事实包里没有的数字。
    case fabricatedNumber(String)
    /// 引用了不存在的事实编号。
    case unknownEvidence([String])
    /// 空标题等无意义输出。
    case emptyOutput
}

public enum InsightFirewall {
    /// 事实包就是"允许的数字全集"——与 Agent 的 NumericFirewall 同一条口径。
    public static func allowedNumbers(_ facts: InsightFacts) -> Set<String> {
        NumericFirewall.allowedNumbers(toolOutputs: [facts.rendered()])
    }

    /// 校验并返回可展示的洞察；不合法直接抛错（调用方回落确定性简报）。
    public static func validate(_ insight: DailyInsight, facts: InsightFacts) throws -> DailyInsight {
        let headline = insight.headline.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = insight.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard insight.isNothing || (!headline.isEmpty && !detail.isEmpty) else {
            throw DailyInsightError.emptyOutput
        }
        if insight.isNothing { return insight }

        let knownIDs = Set(facts.facts.map(\.id))
        let unknown = insight.evidenceIDs.filter { !knownIDs.contains($0) }
        guard unknown.isEmpty else { throw DailyInsightError.unknownEvidence(unknown) }
        guard !insight.evidenceIDs.isEmpty else {
            throw DailyInsightError.unknownEvidence(["(空)"])
        }

        let allowed = allowedNumbers(facts)
        if NumericFirewall.introducesNewNumbers(headline + " " + detail, allowed: allowed) {
            throw DailyInsightError.fabricatedNumber(headline + " " + detail)
        }
        return DailyInsight(
            topic: insight.topic, headline: headline, detail: detail,
            evidenceIDs: insight.evidenceIDs
        )
    }
}

public struct DailyInsightAgent: Sendable {
    private let gateway: any LLMGateway

    public init(gateway: any LLMGateway) {
        self.gateway = gateway
    }

    /// 让模型从事实包里挑**一件**最值得现在告诉用户的事。
    public func insight(facts: InsightFacts) async throws -> DailyInsight? {
        guard !facts.isEmpty else { return nil }
        let system = """
        你是用户的私人财务助理。给你一份已经算好的事实清单（每行以 S1、S2… 编号）。
        任务：选出**一件**最值得现在告诉用户的事，用两句话说明。
        铁律（违反即整条作废）：
        1) 只许挑一件事，不要罗列所有事实；
        2) **禁止写出任何数字**——需要引用某条事实的地方写槽位 {{S1}}（会被原样替换成该行文字）；
        3) 槽位只能用你放进 evidenceIDs 的编号；headline 里可以不带槽位（纯措辞）；
        4) 若清单里没有值得打扰用户的事，返回 topic="none"；
        5) 只输出 JSON：{"topic":"spending|forecast|goal|subscription|anomaly|none","headline":"一句话标题","detail":"一到两句解释，数字用槽位","evidenceIDs":["S1"]}
        """
        let user = "事实清单：\n\(facts.rendered())"

        let response: DailyInsight = try await gateway.generate(request: StructuredLLMRequest(
            promptVersion: "daily-insight-2",
            schemaVersion: "daily-insight-2",
            systemPrompt: system,
            userContent: user,
            model: ModelDescriptor(provider: "gateway", model: "router", version: nil),
            maxTokens: 400
        ))
        if response.isNothing { return nil }
        // **占位符管线**：数字不过模型的手（与 ExplanationAgent v2 同一根治）。
        let rendered = try Self.renderTemplates(response, facts: facts)
        return try InsightFirewall.validate(rendered, facts: facts)
    }

    // MARK: - 模板渲染

    enum TemplateError: Error, Equatable {
        /// 槽位之外出现裸数字（数字还在模型手里 = 归属错的可能回来了）。
        case rawDigitInTemplate
        /// 用了没引用的事实、或引用了不存在的事实。
        case unknownSlot(String)
    }

    /// 把模板里的 `{{S1}}` 替换成**被引用事实行**的原文。
    ///
    /// 规则：
    ///   · 槽位之外出现任何数字 → 拒绝（数字必须在槽位里）；
    ///   · 槽位必须同时满足「在 evidenceIDs 里」与「在事实包里存在」——
    ///     前者是模型声明的"我看了什么"，后者是事实包的真实编号，两者都要对得上。
    public static func renderTemplates(_ insight: DailyInsight, facts: InsightFacts) throws -> DailyInsight {
        for text in [insight.headline, insight.detail] {
            if hasDigitOutsideSlots(text) { throw TemplateError.rawDigitInTemplate }
        }
        let cited = Set(insight.evidenceIDs)
        let known = Set(facts.facts.map(\.id))
        func substitute(_ text: String) throws -> String {
            var result = ""
            var rest = Substring(text)
            while let start = rest.range(of: "{{") {
                result += rest[..<start.lowerBound]
                let afterStart = rest[start.upperBound...]
                guard let end = afterStart.range(of: "}}") else {
                    throw TemplateError.unknownSlot(String(text.suffix(8)))
                }
                let token = String(afterStart[..<end.lowerBound])
                rest = afterStart[end.upperBound...]
                guard cited.contains(token), known.contains(token),
                      let fact = facts.fact(id: token) else {
                    throw TemplateError.unknownSlot(token)
                }
                result += fact.text
            }
            result += rest
            return result
        }
        let headline = try substitute(insight.headline)
        let detail = try substitute(insight.detail)
        return DailyInsight(
            topic: insight.topic, headline: headline, detail: detail,
            evidenceIDs: insight.evidenceIDs
        )
    }

    /// `{{...}}` 之外是否还有数字（`PlaceholderScanner` 全项目唯一实现）。
    static func hasDigitOutsideSlots(_ text: String) -> Bool {
        PlaceholderScanner.hasDigitOutsideSlots(text)
    }
}
