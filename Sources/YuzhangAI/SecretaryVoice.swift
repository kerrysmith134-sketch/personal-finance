import Foundation
import YuzhangShared

// 秘书语气（U5，主动式财务秘书的"声音面"）：
// 引擎把数字算对，秘书把话说暖。LLM 只做**重述**——输入是已算好的结论，
// 输出不得出现输入之外的新数字（与 ExplanationAgent 同款 Numeric Verification，
// Fail Closed：验证不过整条退回原文，宁可朴素不可编造）。

public struct SecretaryVoice: Sendable {
    public static let promptVersion = "secretary-voice-1"
    public static let schemaVersion = "secretary-voice-1"

    private let gateway: any LLMGateway

    public init(gateway: any LLMGateway) {
        self.gateway = gateway
    }

    /// 一条重述后的措辞（title/detail 均为引擎数字的子集，由调用方验证）。
    public struct Wording: Codable, Sendable, Equatable {
        public let title: String
        public let detail: String

        public init(title: String, detail: String) {
            self.title = title
            self.detail = detail
        }
    }

    struct WeeklySummaryResponse: Codable {
        let summary: String
    }

    static let systemPrompt = """
    你是用户的贴身财务秘书。输入是系统已经算好的结论（JSON）。
    任务：把 title/detail 重述成对用户说话的口吻——温暖、简短、不啰嗦（title ≤ 20 字，detail ≤ 60 字）。
    铁律：只能使用输入中出现的数字，禁止引入、修改、四舍五入任何数字；禁止编造事实；禁止给投资建议。
    只输出 JSON：{"title": "...", "detail": "..."}
    """

    /// 重述一条干预/洞察的措辞。任何失败（网关不可用/数字幻觉/空文案）→ nil，
    /// 调用方保留引擎原文（INV-18：离线降级路径永远完整）。
    public func rephrase(title: String, detail: String) async -> Wording? {
        guard !title.isEmpty, !detail.isEmpty else { return nil }
        let allowed = Self.allowedNumbers(inTexts: [title, detail])
        let payload = """
        {"title": \(ExplanationAgent.JSONString(title)), "detail": \(ExplanationAgent.JSONString(detail))}
        """
        let request = StructuredLLMRequest<Wording>(
            promptVersion: Self.promptVersion,
            schemaVersion: Self.schemaVersion,
            systemPrompt: Self.systemPrompt,
            userContent: payload,
            model: ModelDescriptor(provider: openAICompatibleProviderName, model: "router", version: nil),
            maxTokens: 200
        )
        do {
            let response = try await gateway.generate(request: request)
            let combined = response.title + " " + response.detail
            guard !combined.isEmpty,
                  !ExplanationAgent.introducesNewNumbers(combined, allowed: allowed) else {
                YuzhangLog.info("秘书语气出现引擎之外的数字，退回原文")
                return nil
            }
            return response
        } catch {
            return nil
        }
    }

    /// 周报归纳：输入引擎周报的全部行，输出 2 句贴心总结。
    /// 同一防火墙：出现周报数字之外的数字 → nil（页面不显示归纳段）。
    public func summarizeWeekly(weekLabel: String, sections: [(title: String, lines: [String])]) async -> String? {
        let allLines = sections.flatMap { $0.lines }
        guard !allLines.isEmpty else { return nil }
        let allowed = Self.allowedNumbers(inTexts: allLines + [weekLabel])
        let sectionJSON = sections.map { section in
            "{\"title\": \(ExplanationAgent.JSONString(section.title)), \"lines\": [\(section.lines.map(ExplanationAgent.JSONString).joined(separator: ","))]}"
        }.joined(separator: ",")
        let payload = """
        {"week": \(ExplanationAgent.JSONString(weekLabel)), "sections": [\(sectionJSON)]}
        """
        let request = StructuredLLMRequest<WeeklySummaryResponse>(
            promptVersion: Self.promptVersion,
            schemaVersion: Self.schemaVersion,
            systemPrompt: """
            你是用户的贴身财务秘书。输入是系统已经算好的周报（JSON）。
            任务：写 2 句以内的贴心总结——先说最值得注意的一件事，再给一句安心的或鼓劲的话。
            铁律：只能使用输入中出现的数字，禁止引入、修改、四舍五入任何数字；禁止编造事实；禁止给投资建议。
            只输出 JSON：{"summary": "..."}
            """,
            userContent: payload,
            model: ModelDescriptor(provider: openAICompatibleProviderName, model: "router", version: nil),
            maxTokens: 200
        )
        do {
            let response = try await gateway.generate(request: request)
            guard !response.summary.isEmpty,
                  !ExplanationAgent.introducesNewNumbers(response.summary, allowed: allowed) else {
                YuzhangLog.info("周报归纳出现引擎之外的数字，不显示")
                return nil
            }
            return response.summary
        } catch {
            return nil
        }
    }

    // MARK: - Numeric Verification（与 ExplanationAgent 同一口径，复用其实现）

    static func allowedNumbers(inTexts texts: [String]) -> Set<String> {
        var allowed: Set<String> = []
        for text in texts {
            let cleaned = text.replacingOccurrences(of: ",", with: "")
            for match in ExplanationAgent.numberRegex.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
                if let range = Range(match.range, in: cleaned) {
                    allowed.insert(ExplanationAgent.normalize(String(cleaned[range])))
                }
            }
        }
        return allowed
    }
}
