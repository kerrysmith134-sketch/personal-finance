import Foundation
import YuzhangFinance

/// 用户对「语账能自己做什么」的显式选择（覆盖冻结默认）。
///
/// 为什么需要：此前「自主授权」只是一张**只读**的档位表——用户看得见却改不了，
/// 而它决定的正是"App 在无人确认下能自己做什么"，属于最该可编辑的一类设置。
///
/// **安全上限（本类型的核心约束）**：`转账` 与 `记账确认` 的上限锁在「需确认」。
/// 把它们设成"自动"等于让 App 在无人确认下动钱，与冻结架构
/// 「Recommendation ≠ Authorization ≠ Execution」直接冲突。用户可以把这些能力调**更保守**，
/// 不能调更激进——这一条由 `AutonomySettingsTests` 守着。
/// 注：不声明 `Sendable`——`UserDefaults` 本身不是 Sendable 类型（它在文档上是线程安全的，
/// 但类型层面没有标注）。本类型只在 MainActor 上使用（设置页与 App 模型），不需要跨隔离传递。
public struct AutonomySettings {
    /// 每个能力最多能选到哪一档。
    public static func maximumLevel(for capability: Capability) -> AutonomyLevel {
        switch capability {
        case .transaction, .transfer:
            // 会真的动钱：永远需要人确认。
            return .confirm
        case .categorization, .reminder, .insight, .goalSuggestion, .budgetChange:
            // 不直接动钱、且可回退：允许交到"自动"。`delegate`（可委托）留给未来的显式授权流程。
            return .auto
        }
    }

    /// 该能力可选的档位（升序）。
    public static func selectableLevels(for capability: Capability) -> [AutonomyLevel] {
        let maxIndex = AutonomyLevel.order.firstIndex(of: maximumLevel(for: capability)) ?? 4
        return Array(AutonomyLevel.order.prefix(maxIndex + 1))
    }

    /// 上限为什么在这里（界面上一句话说明，避免看起来像 bug）。
    public static func capReason(for capability: Capability) -> String? {
        switch capability {
        case .transaction, .transfer:
            return "涉及真实资金变动，必须由你确认（可调更保守，不可调到自动）"
        case .categorization, .reminder, .insight, .goalSuggestion, .budgetChange:
            return nil
        }
    }

    /// 档位的人话说明（滑到哪一档意味着什么）。
    public static func describe(_ level: AutonomyLevel) -> String {
        switch level {
        case .observe: return "只看不说"
        case .explain: return "会解释原因"
        case .suggest: return "给建议，等你决定"
        case .prepare: return "替你算好，等你确认"
        case .confirm: return "动手前一定先问"
        case .auto: return "在你设定的范围内自己做"
        case .delegate: return "可长期委托"
        }
    }

    public static let keyPrefix = "yuzhang.autonomy."

    private let defaults: UserDefaults
    private let frozenDefaults: AutonomyPolicy

    public init(defaults: UserDefaults = .standard, frozenDefaults: AutonomyPolicy = AutonomyPolicy()) {
        self.defaults = defaults
        self.frozenDefaults = frozenDefaults
    }

    /// 当前生效档位：用户的显式选择优先，否则用冻结默认。
    public func level(for capability: Capability) -> AutonomyLevel {
        guard let raw = defaults.string(forKey: Self.keyPrefix + capability.rawValue),
              let chosen = AutonomyLevel(rawValue: raw) else {
            return frozenDefaults.level(for: capability)
        }
        return chosen
    }

    /// 用户是否显式改过这一项（界面据此显示"已调整"）。
    public func isUserSet(_ capability: Capability) -> Bool {
        defaults.string(forKey: Self.keyPrefix + capability.rawValue) != nil
    }

    /// 设置档位。越界会被**夹到**允许范围（不静默接受非法值）。
    public func set(_ level: AutonomyLevel, for capability: Capability) {
        let allowed = Self.selectableLevels(for: capability)
        let clamped = allowed.contains(level) ? level : (allowed.last ?? .confirm)
        defaults.set(clamped.rawValue, forKey: Self.keyPrefix + capability.rawValue)
    }

    /// 恢复冻结默认（把显式选择全部清掉）。
    public func resetToFrozenDefaults() {
        for capability in Capability.allCases {
            defaults.removeObject(forKey: Self.keyPrefix + capability.rawValue)
        }
    }

    /// 每个档位的选择是否被安全上限挡住（界面用来把不可选项标灰并给理由）。
    public func isBlockedBySafetyCap(_ level: AutonomyLevel, for capability: Capability) -> Bool {
        !Self.selectableLevels(for: capability).contains(level)
    }
}
