import Foundation
import YuzhangDomain

// S2：首页注意力呈现的**可测口径**（PRD v3 INV-19/23）。
//
// 背景：ControlTower 决定"什么该浮出来"之后，首页一度自己再算一遍
// （决策卡 + 队列 + 直接读 nudges），于是同一件事可能出现两次、或次级条目超预算。
// 这里把"塔的结果 → 首页呈现"做成纯函数：动作候选最多 1 张决策卡、次级 ≤2、
// 动作候选绝不重复出现在次级里。

public struct AttentionSurface: Sendable, Equatable {
    /// 决策卡（最多 1 张）：动作候选 id。
    public let primaryActionCandidateID: String?
    /// 次级关注（≤ maxSecondary，已排除动作候选与静默项）。
    public let secondaryPlans: [InterventionPlan]
    /// 被塔静默的候选数（留档，不算打扰；用于"为什么没说"的透明展示）。
    public let silencedCount: Int

    public init(
        primaryActionCandidateID: String?, secondaryPlans: [InterventionPlan], silencedCount: Int
    ) {
        self.primaryActionCandidateID = primaryActionCandidateID
        self.secondaryPlans = secondaryPlans
        self.silencedCount = silencedCount
    }
}

public enum AttentionSurfacing {
    /// 从塔的结果计算首页呈现。
    ///
    /// - Parameters:
    ///   - actionCandidateIDs: 哪些候选来自动作信封（由调用方从映射表给出）。
    ///   - maxSecondary: 次级条数上限（默认 2，PRD：1 主 + ≤2 次）。
    public static func surface(
        _ tower: ControlTowerResult,
        actionCandidateIDs: Set<String>,
        maxSecondary: Int = 2
    ) -> AttentionSurface {
        let surfaced = tower.plans.filter { $0.channel != .silent }
        let primary = surfaced.first { actionCandidateIDs.contains($0.candidate.id) }
        let secondary = surfaced
            .filter {
                !actionCandidateIDs.contains($0.candidate.id)
                    && $0.candidate.priority != .p4
            }
            .prefix(max(0, maxSecondary))
        let silenced = tower.plans.count - surfaced.count
        return AttentionSurface(
            primaryActionCandidateID: primary?.candidate.id,
            secondaryPlans: Array(secondary),
            silencedCount: silenced
        )
    }
}
