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

    // MARK: - U1 来源感知闸门（分类专用）
    //
    // 用户诉求：天天记的同类（同一商户反复确认同一分类）不该每笔都重新问；
    // 只有 AI 给出**与历史不一致的新分类建议**时才要人点头。
    // 判据是确定性布尔（建议分类名 == 该商户历史分类名），**不引入概率阈值**
    // ——符合本仓「不让概率值进入权限判断」的红线。
    // `.transaction`（记账确认）档位封顶 `.confirm`，本次不碰：账本仍总有一次人工确认。

    /// 一次分类建议的来源（决定要不要停下来问人）。
    public enum SuggestionOrigin: Sendable, Equatable {
        /// 与该商户历史确认的分类一致（同模式，可直接过）。
        case historicalMatch
        /// 云端/规则给出的分类与历史不符，或该商户首次出现无历史可循（新建议，要问）。
        case novel
    }

    /// 来源感知的"这次能不能不问就填分类"。
    ///
    /// 与 `mayActWithoutAsking` 的区别：后者只看档位（一刀切），这里额外要求
    /// **来源是历史一致**。`.novel` 永远返回 false——哪怕档位是 `.auto`：
    /// `.auto` 的语义是"在你反复确认过的范围内自己做"，而 AI 的新建议不在该范围内。
    public func mayAutoCategorize(
        _ capability: Capability,
        origin: SuggestionOrigin
    ) -> Bool {
        guard origin == .historicalMatch else { return false }
        return mayActWithoutAsking(capability)
    }

    /// 为什么这次没自动分类（按来源给不同文案，便于用户分辨"档位太低" vs "新建议"）。
    public func reasonForAsking(
        _ capability: Capability,
        origin: SuggestionOrigin
    ) -> String? {
        guard !mayAutoCategorize(capability, origin: origin) else { return nil }
        if origin == .novel, mayActWithoutAsking(capability) {
            return "这是一个新分类建议（与你过去的记法不同），先请你过目"
        }
        return reasonForAsking(capability)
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
