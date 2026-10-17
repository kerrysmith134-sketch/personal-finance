import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangShared

// 解释层（AnalysisAgent 的语言面）： FinancialAnswer 的数字全部由引擎算好，
// LLM 只做语言组织——**生成的文本里不得出现引擎数字之外的新数字**
// （Hallucination Firewall 的 Numeric Verification，Fail Closed：验证不过就退回确定性文案）。

public struct ExplanationResponse: Codable, Sendable {
    public let headline: String
    public let detail: String

    public init(headline: String, detail: String) {
        self.headline = headline
        self.detail = detail
    }
}

public final class ExplanationAgent: Sendable {
    public static let promptVersion = "explain-v1"
    public static let schemaVersion = "explanation-1"

    private let gateway: any LLMGateway

    public init(gateway: any LLMGateway) {
        self.gateway = gateway
    }

    /// 返回一句话解释；任何失败（网关错误 / 数字幻觉）都退回确定性 headline（INV-18 + Fail Closed）。
    public func explain(_ answer: FinancialAnswer) async -> String {
        let allowed = Self.allowedNumbers(in: answer)
        let payload = """
        {"headline": \(Self.JSONString(answer.headline)),
          "metrics": [\(answer.keyMetrics.map { "{\"label\": \(Self.JSONString($0.label)), \"value\": \(Self.JSONString(Self.fmt($0.valueMinor)))}" }.joined(separator: ","))],
          "evidence": [\(answer.evidence.map(Self.JSONString).joined(separator: ","))]
        }
        """
        let request = StructuredLLMRequest<ExplanationResponse>(
            promptVersion: Self.promptVersion,
            schemaVersion: Self.schemaVersion,
            systemPrompt: Self.systemPrompt,
            userContent: payload,
            model: ModelDescriptor(provider: openAICompatibleProviderName, model: "router", version: nil),
            maxTokens: 256
        )
        do {
            let response = try await gateway.generate(request: request)
            let combined = response.headline + " " + response.detail
            guard !Self.introducesNewNumbers(combined, allowed: allowed) else {
                YuzhangLog.info("解释层出现引擎之外的数字，退回确定性文案")
                return answer.headline
            }
            return response.headline
        } catch {
            return answer.headline
        }
    }

    // MARK: - Numeric Verification

    /// 允许出现的数字全集：headline/metrics/evidence/calculations 里出现过的所有数值。
    public static func allowedNumbers(in answer: FinancialAnswer) -> Set<String> {
        var allowed: Set<String> = []
        let texts = [answer.headline] + answer.keyMetrics.map { $0.label } + answer.keyMetrics.map { fmt($0.valueMinor) } + answer.evidence + answer.calculations + answer.caveats
        for text in texts {
            let cleaned = text.replacingOccurrences(of: ",", with: "")
            for match in Self.numberRegex.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
                if let range = Range(match.range, in: cleaned) {
                    allowed.insert(normalize(String(cleaned[range])))
                }
            }
        }
        return allowed
    }

    public static func introducesNewNumbers(_ text: String, allowed: Set<String>) -> Bool {
        let cleaned = text.replacingOccurrences(of: ",", with: "")
        for match in numberRegex.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
            if let range = Range(match.range, in: cleaned) {
                let n = normalize(String(cleaned[range]))
                // `String(Int(n) ?? -1)` 是个陷阱：`Int(n)` 是 `Int?`，`String(_:)` 会走
                // `init(describing:)`，于是整数被写成 "Optional(123)" 而永远匹配不上——
                // 大整数会被误判成"新数字"直接拒绝。这里显式解包。
                let asInteger = Int(n).map(String.init)
                if !allowed.contains(n) && !(asInteger.map(allowed.contains) ?? false) {
                    return true
                }
            }
        }
        return false
    }

    static let numberRegex = SafeRegex.makeOrNeverMatch("\\d+(?:\\.\\d+)?")

    /// "3000" / "3000.00" / "3,000" 归一为整数比较口径。
    ///
    /// 实现**共用** `SafeNumber`：这里此前自己写了一份 `String(Int(d))`，
    /// 同样会在模型输出天文数字时 trap；两份实现也让两个防火墙口径悄悄跑偏的风险翻倍。
    static func normalize(_ raw: String) -> String {
        SafeNumber.integerString(raw)
    }

    static func fmt(_ v: Int64) -> String {
        String(format: "%.2f", Double(v) / 100)
    }

    static func JSONString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"" + escaped + "\""
    }

    static let systemPrompt = """
    你是财务解释助手。输入是系统已经算好的结果（JSON）。
    任务：用自然、简短的中文重述 headline（1-2 句，可选 detail 一句）。
    铁律：只能使用输入中出现的数字，禁止引入、修改、四舍五入任何数字；禁止编造事实。
    只输出 JSON：{"headline": "...", "detail": "..."}
    """
}
