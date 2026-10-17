import Foundation

/// 「语账能自己做什么」的**执行闸门**。
///
/// 为什么必须有它：`AutonomyPolicy` 的档位表此前只是**只读展示**；把它做成可编辑之后，
/// 如果没有任何执行路径真的读它，那就是一个**假设置**——用户以为收紧了权限、
/// 实际行为一点没变（比不做这个设置更糟：它消耗的是信任）。
/// 这一层把"档位"翻译成"此刻能不能不问就做"，好让执行路径有个统一的判断点。
public protocol AutonomyLevelProviding: Sendable {
    func level(for capability: Capability) -> AutonomyLevel
}

/// 冻结默认档位（未注入用户选择时的行为，与 docs/01 §6 表一致）。
public struct FrozenAutonomyLevels: AutonomyLevelProviding {
    private let policy: AutonomyPolicy
    public init(policy: AutonomyPolicy = AutonomyPolicy()) { self.policy = policy }
    public func level(for capability: Capability) -> AutonomyLevel { policy.level(for: capability) }
}

/// 闸门：唯一判断"要不要先问"的地方。
public struct AutonomyGate: Sendable {
    public let levels: any AutonomyLevelProviding

    public init(levels: any AutonomyLevelProviding = FrozenAutonomyLevels()) {
        self.levels = levels
    }

    /// 该能力此刻能否**不问就做**。
    ///
    /// 判定刻意保守：只有 `.auto` 及以上才算"不用问"。
    /// `.confirm`（含）以下一律要先问——「需确认」的字面意思就是"动手前一定先问"。
    public func mayActWithoutAsking(_ capability: Capability) -> Bool {
        levels.level(for: capability) >= .auto
    }

    /// 为什么这次没有自动做（给界面/草稿用；允许自动时为 nil）。
    public func reasonForAsking(_ capability: Capability) -> String? {
        guard !mayActWithoutAsking(capability) else { return nil }
        return "按你的「自主授权」设置，「\(capability.displayName)」现在只给建议、不替你做"
    }
}

extension Capability {
    /// 界面与文案里的中文名（只此一处，避免各页自己写一套）。
    public var displayName: String {
        switch self {
        case .categorization: return "自动分类"
        case .reminder: return "提醒"
        case .insight: return "洞察"
        case .goalSuggestion: return "目标建议"
        case .budgetChange: return "预算调整"
        case .transaction: return "记账确认"
        case .transfer: return "转账"
        case .learning: return "自主改进"
        }
    }
}
