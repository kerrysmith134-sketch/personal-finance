import Foundation
import YuzhangDomain

// C2（docs/40 / PRD v3 S3「授权升降级」）：**授权升降级建议**。
//
// 边界：这里只产出**建议**，不直接改用户设置——授权是用户的决定，
// 自动改档位会让"我明明设置过"变成谎言。建议由界面一键应用（可撤销）。
//
// 数据来源：动作结果统计（ActionOutcomeStats，S3）；样本不足不下结论。

public struct AutonomyTierSuggestion: Hashable, Sendable {
    public let capability: Capability
    public let current: AutonomyLevel
    public let suggested: AutonomyLevel
    /// 人话原因（带数字）。
    public let reason: String
    /// true = 建议升档；false = 建议降档。
    public let isUpgrade: Bool
}

public enum AutonomyEscalationAdvisor {
    /// 动作能力 ↔ 授权能力（只列有对应关系的；其余动作的能力上限由项目硬约束兜底）。
    public static let actionCapabilityMap: [Capability: ActionCapability] = [
        .categorization: .categorizeBatch,
        .budgetChange: .budgetAdjust,
        .goalSuggestion: .goalCreate,
    ]

    public static func suggest(
        stats: ActionOutcomeStats,
        levels: [Capability: AutonomyLevel]
    ) -> [AutonomyTierSuggestion] {
        var suggestions: [AutonomyTierSuggestion] = []
        for capability in Capability.allCases {
            guard let actionCapability = actionCapabilityMap[capability],
                  let actionStats = stats.stats(for: actionCapability),
                  actionStats.settled >= 10 else { continue }
            let current = levels[capability] ?? .confirm
            let order = AutonomyLevel.order
            guard let currentIndex = order.firstIndex(of: current) else { continue }

            // 先看降档（撤销率高 = 质量差），再看升档（接受率高 = 可以少问）
            if let revokeRate = actionStats.revokeRate, revokeRate >= 0.25,
               currentIndex > 0 {
                let suggested = order[currentIndex - 1]
                suggestions.append(AutonomyTierSuggestion(
                    capability: capability, current: current, suggested: suggested,
                    reason: "「\(capability.displayName)」最近 \(actionStats.settled) 次里被撤销 \(actionStats.revoked) 次，建议回到更保守的一档",
                    isUpgrade: false
                ))
                continue
            }
            if let successRate = actionStats.successRate, successRate >= 0.9,
               currentIndex < order.count - 1, current != .delegate {
                let suggested = order[currentIndex + 1]
                suggestions.append(AutonomyTierSuggestion(
                    capability: capability, current: current, suggested: suggested,
                    reason: "「\(capability.displayName)」最近 \(actionStats.settled) 次成功 \(actionStats.verified) 次（\(Int((successRate * 100).rounded()))%），可以减少确认",
                    isUpgrade: true
                ))
            }
        }
        return suggestions
    }
}

// C6（docs/40 / docs/26）：**学习结果的自动应用**——但只允许"可回测、可撤销"的那类。
//
// docs/26 留的活口是"自动应用还没接线，等回测数据"。这里把**判定口径**先落地：
// 只有同时满足（可执行、可撤销、样本足够、置信度足够、属于安全类别）才允许自动应用；
// 其余一律留在"建议"状态等用户点采纳。自动应用的记录同样进回测链（可撤销）。
public struct LearningAutoAdoptionPolicy: Sendable {
    public let minimumObservations: Int
    public let minimumOccurrences: Int
    public let minimumConfidence: Double

    public init(
        minimumObservations: Int = 12,
        minimumOccurrences: Int = 3,
        minimumConfidence: Double = 0.9
    ) {
        self.minimumObservations = minimumObservations
        self.minimumOccurrences = minimumOccurrences
        self.minimumConfidence = minimumConfidence
    }

    public func mayAutoAdopt(_ insight: Insight) -> Bool {
        guard let proposal = insight.proposal else { return false }
        // 不变量：自动应用必须可撤销、且真的会改变行为（否则"应用"是假的）
        guard proposal.isReversible, proposal.isWiredUp else { return false }
        switch insight.kind {
        case .consistentHabit, .learnedMappingUnstable:
            break
        case .modalityWeakness, .fieldWeakness:
            return false   // 解析器行为改动影响面大，等用户确认
        }
        guard insight.observations >= minimumObservations,
              insight.occurrences >= minimumOccurrences,
              insight.confidence >= minimumConfidence,
              insight.counterexamples <= max(1, insight.occurrences / 5) else {
            return false
        }
        return true
    }
}
