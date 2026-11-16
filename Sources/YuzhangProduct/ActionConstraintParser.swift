import Foundation
import YuzhangDomain
import YuzhangFinance

// S4（PRD v3 P2 ②）：**把用户说过的硬约束变成记忆**。
//
// 现状：记忆否决链路已经存在（`preference.action.<capability>.disabled` → 候选被否决），
// 但**没人往里写**——用户说"以后别自动改我的预算"只能被当成一句普通的话（甚至被记成交易）。
// 这里补上确定性的捕获：不经过模型（INV-02），可解释、可收回（Me → 如何理解我）。
//
// 误伤防护（很重要）：这是**记账入口**，误判会把用户的话变成记忆而不是账。
// 所以只在"明显的约束句式"下命中：
//   · 必须同时有禁止语（不要/别/不许/不准/停止/别再/以后不要…）
//   · 且提到能力关键词（预算/分类/目标/订阅/提醒）或"自动…钱/账"
//   · 且带长期语气（以后/再/永远/一直）或"自动"
// 正常的"别买奶茶 20"不会命中（没有能力词、没有长期语气）。

public struct ActionConstraintDraft: Sendable, Equatable {
    /// 记忆键：`preference.action.<capability>.disabled` /
    /// `constraint.buffer.protected` / `preference.action.all.disabled`。
    public let memoryKey: String
    /// 记忆值 = 用户原话（审计/展示都直接用它）。
    public let value: String
    /// 受影响的动作能力（nil = 全局或缓冲金约束）。
    public let capability: ActionCapability?
    /// 人话确认（写入后横幅展示）。
    public let confirmation: String

    public func memory(at now: Date) -> MemoryItem {
        MemoryItem(
            kind: .userStatement, key: memoryKey, value: value, source: "user",
            confidence: 0.92, evidenceCount: 1, scopeDays: 365, createdAt: now
        )
    }
}

public enum ActionConstraintParser {
    private static let prohibitions = ["以后不要", "以后别再", "不要再", "不许", "不准", "别再", "停止", "不要", "别"]
    private static let longTermTokens = ["以后", "再", "永远", "一直"]

    private static let capabilityKeywords: [(keywords: [String], capability: ActionCapability)] = [
        (["预算"], .budgetAdjust),
        (["分类", "归类"], .categorizeBatch),
        (["目标", "存钱计划"], .goalCreate),
        (["订阅", "会员"], .subscriptionMarkCancelled),
        (["提醒"], .reminderCreate),
    ]

    private static let bufferKeywords = ["应急金", "现金底线", "保命钱", "备用金"]
    private static let globalKeywords = ["动我的钱", "改我的账", "替我决定", "自动执行", "自动动手"]

    public static func parse(_ text: String) -> ActionConstraintDraft? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return nil }
        guard prohibitions.contains(where: { trimmed.contains($0) }) else { return nil }
        let hasLongTerm = longTermTokens.contains(where: { trimmed.contains($0) })

        // 1) 缓冲金保护（"以后别动应急金"）
        if bufferKeywords.contains(where: { trimmed.contains($0) }) {
            return ActionConstraintDraft(
                memoryKey: "constraint.buffer.protected",
                value: trimmed, capability: nil,
                confirmation: "记住了：应急金不动你的。（可在「我的 → 语账如何理解我」里收回）"
            )
        }

        // 2) 具体能力（必须提到能力词）
        if let matched = capabilityKeywords.first(where: { entry in
            entry.keywords.contains(where: { trimmed.contains($0) })
        }) {
            let capability = matched.capability
            // 没有长期语气时，"别买预算本 20 块"可能只是记账——要求"自动"或长期语气才算约束
            guard hasLongTerm || trimmed.contains("自动") else { return nil }
            return ActionConstraintDraft(
                memoryKey: "preference.action.\(capability.rawValue).disabled",
                value: trimmed, capability: capability,
                confirmation: "记住了：以后不自动「\(capability.displayName)」，每次都会先问你。（可收回）"
            )
        }

        // 3) 全局：只说"别自动动我的钱/替我决定"
        if trimmed.contains("自动"), globalKeywords.contains(where: { trimmed.contains($0) }) {
            return ActionConstraintDraft(
                memoryKey: "preference.action.all.disabled",
                value: trimmed, capability: nil,
                confirmation: "记住了：所有动作都先问你，不再自动执行。（可收回）"
            )
        }
        return nil
    }
}
