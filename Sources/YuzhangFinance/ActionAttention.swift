import Foundation
import YuzhangDomain

// S2：动作信封进入**同一个注意力仲裁**（PRD v3 INV-19/23）。
//
// 此前决策卡在首页独立渲染，与「秘书简报/工作队列」是两条并行通道——
// 用户同一天可能同时看到一张决策卡 + 若干条洞察，注意力预算形同虚设。
// 现在：信封先转成 `IntelligenceCandidate`，与洞察/预算/目标候选同台过 ControlTower，
// 由塔决定"今天说/攒着/留档"；首页只渲染塔的决定。

public extension IntelligenceCandidate {
    /// 动作信封 → 塔候选。
    ///
    /// 优先级 P1：需要用户决定、且可执行（比"洞察"更该占注意力），
    /// 但不越级到 P0（P0 留给安全/流动性）。
    /// `episodeKey` 以 `action:` 前缀标记，让上层能把它映射回信封渲染成决策卡。
    static func fromActionEnvelope(
        _ envelope: ActionEnvelope, now: Date,
        stats: ActionOutcomeStats? = nil
    ) -> IntelligenceCandidate {
        // S3 结果回流：撤销/失败/"不做"多的能力 → 降权；
        // 失败率极高 → 从 P1 降到 P2（不再享受"P1 免注意力预算"的特权，往后排）。
        var priority: PriorityLevel = .p1
        var materiality = 0.85
        if let stats {
            materiality *= stats.reliabilityWeight(for: envelope.capability)
            if case .pauseCapability = stats.autonomyAdvice(for: envelope.capability) {
                priority = .p2
            }
        }
        return IntelligenceCandidate(
            id: "action:\(envelope.id.rawValue.uuidString)",
            source: Self.actionSource,
            title: envelope.previewText,
            detail: envelope.impact.summary.isEmpty ? envelope.intent : envelope.impact.summary,
            priority: priority,
            // 动作候选的"重要"体现在"需要你决定"，可行动价值满分（点一下就能办）。
            materiality: materiality,
            interventionValue: 1.0,
            requiresAction: true,
            evidenceCount: envelope.evidence.count,
            // 24 小时未处理自动过期（store 的 expireStale 是另一道闸；这里让塔也提前剔除）
            expiresAt: envelope.createdAt.addingTimeInterval(86_400),
            episodeKey: "action:\(envelope.id.rawValue.uuidString)"
        )
    }

    /// 候选来源标记：用于区分"动作候选"与其他干预（渲染与统计都靠它）。
    static let actionSource = "actionEnvelope"

    /// 该候选是否来自一个动作信封（是则首页渲染成决策卡，而不是普通洞察行）。
    var isActionEnvelopeCandidate: Bool { source == Self.actionSource }
}
