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
        case .learning:
            // **自主改进的上限是"自动"，但默认只到"建议"。**
            // 允许用户主动放开自动应用（他可能确实想让它自己调），
            // 但不作为默认——自进化最该保守的地方就在这里：分类错了改一下就好，
            // 而"系统自己改了行为"错了会一路错下去。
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
        case .learning:
            return "默认只到「建议」：我发现规律会告诉你，但不会自己改行为——"
                + "你可以调高，让它自己调整；调高后每次改动仍会被回测，变差会自动提示撤回"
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

    /// 档位的短标签（滑杆/建议文案用；`describe` 是整句解释）。
    public static func label(_ level: AutonomyLevel) -> String {
        switch level {
        case .observe: return "只看"
        case .explain: return "解释"
        case .suggest: return "建议"
        case .prepare: return "准备好"
        case .confirm: return "确认"
        case .auto: return "自动"
        case .delegate: return "委托"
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
        // **读取也要钳到安全上限**：`set` 会夹，但存储可能是旧版本写的、或被别处
        // 直接改过（Schema 无关的 UserDefaults 很容易被越界写入）。
        // 不钳的话，「转账 = 自动」这种非法档位会被执行路径直接采纳——那是让 App
        // 在无人确认下动钱，违反冻结架构（Recommendation ≠ Authorization ≠ Execution）。
        // AutonomyLevel 是 Comparable（order 唯一实现），min 即可。
        return min(chosen, Self.maximumLevel(for: capability))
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

    // 注：曾有一个 `isBlockedBySafetyCap(_:for:)` 声称"界面用来把不可选项标灰"，
    // 但界面实际用的是 `selectableLevels(for:)`（`MeScreen`）——它零引用，已删除。
    // 判断"某档能不能选"只有一处：`selectableLevels`。

    /// 这一档**当前版本是否真的会改变行为**（界面据此如实标注）。
    ///
    /// 为什么必须写清楚：`AutonomyGate` 目前只在「自动分类」这条路径上生效。
    /// 其余能力无论选哪档，引擎行为都一样（它们本来就只会"建议/生成待确认"）。
    /// 让用户以为调低某项就收紧了权限，而实际没变，比不做这个设置更糟。
    public static func takesEffect(_ capability: Capability) -> Bool {
        switch capability {
        case .categorization:
            return true          // 决定记一笔时语账会不会替你选分类
        case .learning:
            return true          // 决定"自动应用洞见"这条路径是否真的生效
        case .reminder, .insight, .goalSuggestion, .budgetChange, .transaction, .transfer:
            return false
        }
    }

    /// 这一档当前的实际效果说明（界面上逐项显示）。
    public static func effectDescription(for capability: Capability) -> String {
        switch capability {
        case .categorization:
            return "生效中：设为「自动」时，与你过去记法一致的同类会直接填分类，不再每笔都问；"
                + "AI 给出与你历史不一致的新分类建议时，仍会先请你点头。调低后所有分类都由你确认"
        case .transaction:
            return "生效中：记账始终需要你确认（当前版本没有自动入账通道）"
        case .transfer:
            return "生效中：转账始终需要你确认（当前版本不会自动发起）"
        case .learning:
            return "生效中：设为「建议」时我只报告发现、不自己改行为；调高后我会自动应用改动，"
                + "并逐条回测——没效果会说没效果，变差会提示撤回"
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
