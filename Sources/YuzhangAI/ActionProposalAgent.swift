import Foundation
import YuzhangFinance
import YuzhangShared

// 可执行提议的措辞层：AI 只能从确定性检测器给出的候选里**选一条并解释**，
// 不能发明动作、不能编数字。
//
// 与 `DailyInsightAgent` 同一套纪律，多两条硬约束：
//   1. `proposalID` 必须是候选里真实存在的 id（否则拒绝）；
//   2. 归类类提议的 `categoryName` 必须**逐字**来自本机分类名单（否则拒绝）。
// 用户点确认后，动作仍由既有链路执行——AI 从不直接写账本。

public struct ActionProposalMessage: Codable, Sendable, Equatable {
    public let proposalID: String
    public let headline: String
    public let detail: String
    /// 归类类提议的目标分类（必须逐字来自本机名单）；其它类型为 nil。
    public let categoryName: String?

    public init(
        proposalID: String, headline: String, detail: String, categoryName: String? = nil
    ) {
        self.proposalID = proposalID
        self.headline = headline
        self.detail = detail
        self.categoryName = categoryName
    }
}

public enum ActionProposalError: Error, Equatable {
    case unknownProposal(String)
    case fabricatedNumber(String)
    case emptyOutput
    /// 模板槽位不认识或越界。
    case unknownSlot(String)
    /// 归类提议的目标分类不在本机名单里（幻觉类目）。
    case unknownCategory(String)
}

public struct ActionProposalAgent: Sendable {
    private let gateway: any LLMGateway

    public init(gateway: any LLMGateway) {
        self.gateway = gateway
    }

    /// 从候选中挑一条值得打扰用户的，并写清"为什么这么建议"。
    /// 没有候选 / 模型认为不值得问 → nil。
    ///
    /// - Parameter categories: 本机真实分类名（归类类提议只能从这里逐字选）。
    public func propose(
        candidates: [ProposedAction],
        categories: [String] = []
    ) async throws -> ActionProposalMessage? {
        guard let primary = candidates.first else { return nil }

        let system = """
        你是用户的私人财务助理。给你几条**已经由本机检测器命中**的待处理项（每条有 id、类型与事实行）。
        任务：挑一条最值得现在确认的，用两句话说明，并给出建议。
        铁律（违反即整条作废）：
        1) proposalID 必须逐字取自候选的 id；
        2) **禁止写出任何数字**——需要引用事实的地方写槽位 {{E0}}、{{E1}}（按顺序对应该候选的事实行，原样替换）；
        3) 语气是"请确认"，不是"我替你改了"——最终由用户点按钮决定；
        4) 若类型是 classifyUncategorized，必须额外给出 "categoryName"，且必须从下面的分类名单里**逐字**选；
        5) 只输出 JSON：{"proposalID":"…","headline":"一句话","detail":"一到两句理由，数字用槽位","categoryName":"分类名或省略"}
        分类名单（仅归类类需要，逐字选，不许自创）：\(categories.isEmpty ? "（无可选分类）" : categories.joined(separator: "、"))
        """
        let renderedCandidates = candidates.map { candidate in
            "id: \(candidate.id)\n类型: \(candidate.kind.rawValue)\n"
                + candidate.evidence.map { "- \($0)" }.joined(separator: "\n")
        }.joined(separator: "\n\n")

        let response: ActionProposalMessage = try await gateway.generate(request: StructuredLLMRequest(
            promptVersion: "action-proposal-3",
            schemaVersion: "action-proposal-3",
            systemPrompt: system,
            userContent: "候选：\n\(renderedCandidates)",
            model: ModelDescriptor(provider: "gateway", model: "router", version: nil),
            maxTokens: 300
        ))
        guard let action = candidates.first(where: { $0.id == response.proposalID }) else {
            throw ActionProposalError.unknownProposal(response.proposalID)
        }
        // **占位符管线**：数字不过模型的手（与 ExplanationAgent v2 同一根治）。
        let rendered = try Self.renderTemplates(response, candidate: action)
        return try Self.validate(
            rendered, candidates: candidates, categories: categories, fallback: primary
        )
    }

    // MARK: - 模板渲染

    /// 把模板里的 `{{E0}}…` 替换成该候选事实行原文。
    /// 槽位索引必须落在候选的事实行范围内；槽位之外出现任何数字 → 拒绝。
    public static func renderTemplates(
        _ message: ActionProposalMessage, candidate: ProposedAction
    ) throws -> ActionProposalMessage {
        for text in [message.headline, message.detail] {
            if PlaceholderScanner.hasDigitOutsideSlots(text) {
                throw ActionProposalError.fabricatedNumber(text)
            }
        }
        func substitute(_ text: String) throws -> String {
            var result = ""
            var rest = Substring(text)
            while let start = rest.range(of: "{{") {
                result += rest[..<start.lowerBound]
                let afterStart = rest[start.upperBound...]
                guard let end = afterStart.range(of: "}}") else {
                    throw ActionProposalError.unknownSlot(String(text.suffix(8)))
                }
                let token = String(afterStart[..<end.lowerBound])
                rest = afterStart[end.upperBound...]
                guard token.hasPrefix("E"), let index = Int(token.dropFirst()),
                      candidate.evidence.indices.contains(index) else {
                    throw ActionProposalError.unknownSlot(token)
                }
                result += candidate.evidence[index]
            }
            result += rest
            return result
        }
        let headline = try substitute(message.headline)
        let detail = try substitute(message.detail)
        return ActionProposalMessage(
            proposalID: message.proposalID, headline: headline, detail: detail,
            categoryName: message.categoryName
        )
    }

    /// 校验：id 真实、数字来自该候选、分类名逐字命中、文案非空。
    public static func validate(
        _ message: ActionProposalMessage,
        candidates: [ProposedAction],
        categories: [String] = [],
        fallback: ProposedAction
    ) throws -> ActionProposalMessage {
        guard let action = candidates.first(where: { $0.id == message.proposalID }) else {
            throw ActionProposalError.unknownProposal(message.proposalID)
        }
        let headline = message.headline.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = message.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !headline.isEmpty, !detail.isEmpty else { throw ActionProposalError.emptyOutput }

        let allowed = NumericFirewall.allowedNumbers(
            toolOutputs: action.evidence + [MoneyText.format(minor: action.amountMinor)]
        )
        if NumericFirewall.introducesNewNumbers(headline + " " + detail, allowed: allowed) {
            throw ActionProposalError.fabricatedNumber(headline + " " + detail)
        }

        var category: String?
        if action.kind == .classifyUncategorized {
            let name = message.categoryName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // 必须有分类、且逐字在名单里——与 SmartCategorizer 同一道防幻觉。
            guard !name.isEmpty, categories.contains(name) else {
                throw ActionProposalError.unknownCategory(name)
            }
            category = name
        }
        return ActionProposalMessage(
            proposalID: action.id, headline: headline, detail: detail, categoryName: category
        )
    }
}
