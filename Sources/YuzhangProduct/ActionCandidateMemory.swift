import Foundation
import YuzhangDomain
import YuzhangFinance

// S3（PRD v3 P2 ②）：把 Memory 接进候选——**引用**（证据可点开）与**否决**（用户说过的硬偏好）。
//
// 放在 Product：ActionCandidate 是产品层概念；记忆上下文在 Finance（纯领域规则）。
// 边界：这里只影响"提议什么/附带什么证据"，不写账本（INV-15）。

public enum ActionCandidateMemory {
    public enum Enrichment: Equatable, Sendable {
        /// 附加了记忆证据（可能为空数组 = 没有相关记忆）。
        case enriched(ActionCandidate)
        /// 被用户说过的硬偏好否决（reason 是人话，可直接展示）。
        case vetoed(reason: String)
    }

    /// 用记忆上下文丰富候选。
    public static func enrich(
        _ candidate: ActionCandidate, memories: ActionMemoryContext
    ) -> Enrichment {
        let text = candidate.previewText + "。" + candidate.impact.summary
        if let veto = memories.veto(capability: candidate.capability, text: text) {
            return .vetoed(reason: veto.explanation)
        }
        let extra = memories.evidence(for: candidate.capability, text: text)
        guard !extra.isEmpty else { return .enriched(candidate) }
        return .enriched(ActionCandidate(
            capability: candidate.capability,
            intent: candidate.intent,
            // 记忆证据排在后面：确定性证据（账本）在前，记忆在后（可信度分级）
            evidence: candidate.evidence + extra,
            impact: candidate.impact,
            previewText: candidate.previewText,
            autonomyLevel: candidate.autonomyLevel,
            payloadJSON: candidate.payloadJSON,
            idempotencyKey: candidate.idempotencyKey
        ))
    }
}
