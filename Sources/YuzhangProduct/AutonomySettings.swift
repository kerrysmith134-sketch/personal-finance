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

    /// 这一档**当前版本是否真的会改变行为**（界面据此如实标注）。
    ///
    /// 为什么必须写清楚：`AutonomyGate` 目前只在「自动分类」这条路径上生效。
    /// 其余能力无论选哪档，引擎行为都一样（它们本来就只会"建议/生成待确认"）。
    /// 让用户以为调低某项就收紧了权限，而实际没变，比不做这个设置更糟。
    public static func takesEffect(_ capability: Capability) -> Bool {
        switch capability {
        case .categorization:
            return true          // 决定记一笔时语账会不会替你选分类
        case .reminder, .insight, .goalSuggestion, .budgetChange, .transaction, .transfer:
            return false
        }
    }

    /// 这一档当前的实际效果说明（界面上逐项显示）。
    public static func effectDescription(for capability: Capability) -> String {
        switch capability {
        case .categorization:
            return "生效中：设为「自动」时语账会直接填分类；调低后只给候选，由你确认"
        case .transaction:
            return "生效中：记账始终需要你确认（当前版本没有自动入账通道）"
        case .transfer:
            return "生效中：转账始终需要你确认（当前版本不会自动发起）"
        case .reminder, .insight, .goalSuggestion, .budgetChange:
            return "仅记录偏好：当前版本这些能力本来就只「给建议/生成待确认」，调档暂不改变行为"
        }
    }
}

/// 把用户在「自主授权」里的选择接到 `AutonomyGate` 的档位协议上。
///
/// `@unchecked Sendable` 的理由：`UserDefaults` 在 Apple 文档里是**线程安全**的
/// （只是类型层面没有标注），这里每次只做一次字典查询、不缓存任何可变状态，
/// 因此跨隔离读取是安全的。写成快照值类型也能编译，但那样"改了设置要重建管线才生效"，
/// 设置页会变成"改完当下没反应"。
public struct UserChosenAutonomyLevels: AutonomyLevelProviding, @unchecked Sendable {
    private let settings: AutonomySettings

    public init(settings: AutonomySettings = AutonomySettings()) {
        self.settings = settings
    }

    public func level(for capability: Capability) -> AutonomyLevel {
        settings.level(for: capability)
    }
}
