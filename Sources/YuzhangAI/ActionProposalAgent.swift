import Foundation
import YuzhangFinance
import YuzhangShared

// 可执行提议的措辞层：AI 只能从确定性检测器给出的候选里**选一条并解释**，
// 不能发明动作、不能编数字。
//
// 与 `DailyInsightAgent` 同一套纪律，多一条硬约束：
//   `proposalID` 必须是候选里真实存在的 id（否则拒绝）。
// 用户点确认后，动作仍由既有冲销链路执行——AI 从不直接写账本。

public struct ActionProposalMessage: Codable, Sendable, Equatable {
    public let proposalID: String
    public let headline: String
    public let detail: String

    public init(proposalID: String, headline: String, detail: String) {
        self.proposalID = proposalID
        self.headline = headline
        self.detail = detail
    }
}

public enum ActionProposalError: Error, Equatable {
    case unknownProposal(String)
    case fabricatedNumber(String)
    case emptyOutput
}

public struct ActionProposalAgent: Sendable {
    private let gateway: any LLMGateway

    public init(gateway: any LLMGateway) {
        self.gateway = gateway
    }

    /// 从候选中挑一条值得打扰用户的，并写清"为什么怀疑"。
    /// 没有候选 / 模型认为不值得问 → nil。
    public func propose(candidates: [ProposedAction]) async throws -> ActionProposalMessage? {
        guard let primary = candidates.first else { return nil }

        let system = """
        你是用户的私人财务助理。给你几条**已经由本机检测器命中**的疑似问题（每条有 id 与事实）。
        任务：挑一条最值得现在确认的，用两句话说明，并给出建议动作。
        规则：
        1) proposalID 必须逐字取自候选的 id；
        2) 提到任何数字都必须逐字来自该候选的事实；
        3) 语气是"请确认"，不是"我替你改了"——最终由用户点按钮决定；
        4) 只输出 JSON：{"proposalID":"…","headline":"一句话","detail":"一两句理由"}
        """
        let rendered = candidates.map { candidate in
            "id: \(candidate.id)\n" + candidate.evidence.map { "- \($0)" }.joined(separator: "\n")
        }.joined(separator: "\n\n")

        let response: ActionProposalMessage = try await gateway.generate(request: StructuredLLMRequest(
            promptVersion: "action-proposal-1",
            schemaVersion: "action-proposal-1",
            systemPrompt: system,
            userContent: "候选：\n\(rendered)",
            model: ModelDescriptor(provider: "gateway", model: "router", version: nil),
            maxTokens: 300
        ))
        return try Self.validate(response, candidates: candidates, fallback: primary)
    }

    /// 校验：id 真实、数字来自该候选、文案非空。
    public static func validate(
        _ message: ActionProposalMessage,
        candidates: [ProposedAction],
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
        return ActionProposalMessage(
            proposalID: action.id, headline: headline, detail: detail
        )
    }
}
