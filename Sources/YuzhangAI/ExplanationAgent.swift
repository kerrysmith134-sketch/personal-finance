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
    public static let promptVersion = "explain-v2"
    public static let schemaVersion = "explanation-2"

    private let gateway: any LLMGateway

    public init(gateway: any LLMGateway) {
        self.gateway = gateway
    }

    /// 返回一句话解释；任何失败（网关错误 / 模板不合法）都退回确定性 headline（INV-18 + Fail Closed）。
    public func explain(_ answer: FinancialAnswer) async -> String {
        let payload = """
        {"headline": \(Self.JSONString(answer.headline)),
          "metrics": [\(answer.keyMetrics.enumerated().map { index, metric in
              "{\"slot\": \"m\(index)\", \"label\": \(Self.JSONString(metric.label)), \"value\": \(Self.JSONString(Self.fmt(minor: metric.valueMinor, currency: metric.currency)))}"
          }.joined(separator: ","))],
          "evidence": [\(answer.evidence.enumerated().map { index, text in "{\"slot\": \"e\(index)\", \"text\": \(Self.JSONString(text))}" }.joined(separator: ","))],
          "calculations": [\(answer.calculations.enumerated().map { index, text in "{\"slot\": \"c\(index)\", \"text\": \(Self.JSONString(text))}" }.joined(separator: ","))]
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
            // **占位符管线**：模板不合法（含裸数字/未知槽位）→ 整条拒绝。
            let rendered = try Self.render(response, in: answer)
            // 双保险：替换是机械的，但最后仍过一遍数字防火墙（口径打架时兜底）。
            let allowed = Self.allowedNumbers(in: answer)
            let combined = rendered.headline + " " + rendered.detail
            guard !Self.introducesNewNumbers(combined, allowed: allowed) else {
                YuzhangLog.info("解释层出现引擎之外的数字，退回确定性文案")
                return answer.headline
            }
            return rendered.headline
        } catch {
            YuzhangLog.info("解释层退回确定性文案：\(String(describing: error))")
            return answer.headline
        }
    }

    // MARK: - 占位符渲染（"数字对、归属错"的根治）

    /// 把模型给的**模板**渲染成最终文案。
    ///
    /// 槽位语法：`{{mN}}` = 第 N 个指标的金额，`{{mN.label}}` = 其标签，
    /// `{{eN}}` / `{{cN}}` = 证据/计算行原文。
    ///
    /// 为什么这是根治：旧防火墙只验证"数字在允许集合里"——「交通花了 ¥300」
    /// （¥300 其实是餐饮的）能原样通过，因为**数字经过了模型的手**。
    /// 模板里禁止出现任何裸数字，数字由 App 从确定性数据替换——归属错在物理上不再可能。
    public static func render(_ template: ExplanationResponse, in answer: FinancialAnswer) throws -> ExplanationResponse {
        // 逐字符扫描：`{{...}}` 之外出现任何数字都拒绝。
        for text in [template.headline, template.detail] {
            if hasDigitOutsideSlots(text) { throw ExplanationError.rawDigitInTemplate }
        }
        let headline = try substitute(template.headline, in: answer)
        let detail = try substitute(template.detail, in: answer)
        return ExplanationResponse(headline: headline, detail: detail)
    }

    enum ExplanationError: Error, Equatable {
        /// 模板里出现了槽位之外的裸数字（旧式回答——正是"归属错"的载体）。
        case rawDigitInTemplate
        /// 槽位名字不认识，或索引越界。
        case unknownSlot(String)
    }

    /// `{{...}}` 之外是否还有数字。
    static func hasDigitOutsideSlots(_ text: String) -> Bool {
        var remaining = Substring(text)
        while let start = remaining.range(of: "{{") {
            guard let end = remaining.range(of: "}}", range: start.upperBound..<remaining.endIndex) else {
                // 未闭合的槽位按裸文本处理（里面的数字算裸数字）。
                return remaining[start.lowerBound...].contains(where: \.isNumber)
            }
            remaining = remaining[..<start.lowerBound] + "\u{0}" + remaining[end.upperBound...]
        }
        return remaining.contains(where: { $0.isNumber })
    }

    static func substitute(_ template: String, in answer: FinancialAnswer) throws -> String {
        var result = ""
        var rest = Substring(template)
        while let start = rest.range(of: "{{") {
            result += rest[..<start.lowerBound]
            let afterStart = rest[start.upperBound...]
            guard let end = afterStart.range(of: "}}") else {
                throw ExplanationError.unknownSlot("{{\(template.suffix(8))")
            }
            let token = String(afterStart[..<end.lowerBound])
            rest = afterStart[end.upperBound...]
            result += try value(for: token, in: answer)
        }
        result += rest
        return result
    }

    static func value(for token: String, in answer: FinancialAnswer) throws -> String {
        // m0 / m0.label
        if token.hasPrefix("m") {
            let body = token.dropFirst()
            if body.hasSuffix(".label") {
                guard let index = Int(body.dropLast(".label".count)),
                      answer.keyMetrics.indices.contains(index) else {
                    throw ExplanationError.unknownSlot(token)
                }
                return answer.keyMetrics[index].label
            }
            guard let index = Int(body), answer.keyMetrics.indices.contains(index) else {
                throw ExplanationError.unknownSlot(token)
            }
            let metric = answer.keyMetrics[index]
            return Self.fmt(minor: metric.valueMinor, currency: metric.currency)
        }
        // e0 / c0
        if token.hasPrefix("e"), let index = Int(token.dropFirst()), answer.evidence.indices.contains(index) {
            return answer.evidence[index]
        }
        if token.hasPrefix("c"), let index = Int(token.dropFirst()), answer.calculations.indices.contains(index) {
            return answer.calculations[index]
        }
        throw ExplanationError.unknownSlot(token)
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

    /// 槽位金额的渲染：走 `MoneyText`（唯一实现，含币种）。
    static func fmt(minor: Int64, currency: CurrencyCode) -> String {
        MoneyText.format(
            minor: minor, currencyCode: currency.rawValue,
            minorUnitScale: currency.minorUnitScale
        )
    }

    static func JSONString(_ s: String) -> String {
        let escaped = s
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"" + escaped + "\""
    }

    static let systemPrompt = """
    你是财务解释助手。输入是系统已经算好的结果（JSON），每条数据都带 slot 名。
    任务：用自然、简短的中文重述 headline（1-2 句，可选 detail 一句）。
    铁律（违反即整条作废）：
    1) **禁止写出任何数字**——需要数字/标签/证据的地方写槽位：{{m0}}、{{m0.label}}、{{e0}}、{{c0}}；
    2) 禁止编造事实、禁止改写槽位里的内容；
    3) 槽位必须来自输入里列出的 slot 名，不许自创。
    只输出 JSON：{"headline": "...", "detail": "..."}（headline/detail 里除槽位外不得含数字字符）
    """
}
