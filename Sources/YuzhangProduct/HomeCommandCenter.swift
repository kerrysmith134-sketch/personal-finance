import Foundation

// UX 重构（docs/47 §2）：首页从「财务仪表盘」改为「Agent Command Center」。
//
// 这个文件只做**展示仲裁**（给定当前状态 → 该显示哪些区块、按什么顺序、代理状态说什么），
// 不引入第二套候选来源：所有输入仍来自 ControlTower 仲裁后的 workQueue / homeDecisionEnvelope /
// attentionSecondaryPlans / AI Insight / Action Envelope 结果——这里只决定**怎么摆**。
// 纯值类型，可单测；View 只按 `sections(for:)` 的顺序渲染。

/// 首页代理状态（诚实四态；没有"正在思考"的假状态）。
public enum HomeAgentStatus: String, CaseIterable, Sendable {
    /// 有需要你决定/核对/处理的事项。
    case active
    /// 已更新、今天没有需要你动手的事（安静是合法且高质量的状态）。
    case idle
    /// 账本不完整（有坏行被隔离 / 读取降级）：结论可能偏低，不能当完全可信。
    case degraded
    /// 账本打不开（bootstrap 失败）：首页只能说明原因并提供重试。
    case unavailable

    public var title: String {
        switch self {
        case .active: return "有待办"
        case .idle: return "已更新"
        case .degraded: return "数据不全"
        case .unavailable: return "暂不可用"
        }
    }

    /// 一句人话说明（与状态一起显示——颜色不是唯一信息通道）。
    public var detail: String {
        switch self {
        case .active: return "有需要你决定或核对的事，处理完就好。"
        case .idle: return "今天的账本已经看过，没有需要你动手的事。"
        case .degraded: return "有一部分账目没读出来，下面的数字可能偏低。"
        case .unavailable: return "账本这次没打开，稍后重试即可。"
        }
    }

    public var level: YZSemanticLevel {
        switch self {
        case .idle: return .healthy
        case .active, .degraded: return .attention
        case .unavailable: return .risk
        }
    }

    public var icon: YZIconName {
        switch self {
        case .idle: return .verify
        case .active: return .attention
        case .degraded: return .attention
        case .unavailable: return .offline
        }
    }
}

/// 首页区块（枚举顺序 = 设计文档规定的渲染顺序）。
public enum HomeSection: String, CaseIterable, Hashable, Sendable {
    /// 今日简报（代理状态 + 今天要处理的事；无事项时是安静的说明）。
    case todayBrief
    /// 已验证成果（代理做完并读回确认的工作；带撤销入口）。
    case verifiedOutcome
    /// 待决策收件箱（待核对 + ControlTower 仲裁出的那 1 个动作候选）。
    case decisionInbox
    /// 关注事项（本周关注 + 长期观察：已验证节省 / 即将扣费）。
    case watchlist
    /// 可放心使用（静态财务指标，不与简报抢主位）。
    case safeToSpend
    /// 最近记录（不多，给一条进账本的路径）。
    case recentActivity
}

public struct HomeCommandCenterInput: Equatable, Sendable {
    public var hasBootstrapFailure: Bool
    public var hasReview: Bool
    public var hasPendingDecision: Bool
    public var hasVerifiedOutcome: Bool
    /// 「今天」有没有内容（AI 提议 / Work Queue）。
    public var hasTodayItems: Bool
    /// 「本周关注 + 长期观察」有没有内容。
    public var hasWatchItems: Bool
    public var hasSafeToSpend: Bool
    public var hasRecentActivity: Bool
    /// 账本不完整（坏行被隔离 / 读取降级）。
    public var isLedgerIncomplete: Bool

    public init(
        hasBootstrapFailure: Bool = false, hasReview: Bool = false, hasPendingDecision: Bool = false,
        hasVerifiedOutcome: Bool = false, hasTodayItems: Bool = false, hasWatchItems: Bool = false,
        hasSafeToSpend: Bool = false, hasRecentActivity: Bool = false, isLedgerIncomplete: Bool = false
    ) {
        self.hasBootstrapFailure = hasBootstrapFailure
        self.hasReview = hasReview
        self.hasPendingDecision = hasPendingDecision
        self.hasVerifiedOutcome = hasVerifiedOutcome
        self.hasTodayItems = hasTodayItems
        self.hasWatchItems = hasWatchItems
        self.hasSafeToSpend = hasSafeToSpend
        self.hasRecentActivity = hasRecentActivity
        self.isLedgerIncomplete = isLedgerIncomplete
    }
}

public enum HomeCommandCenter {
    /// 代理状态（优先级：不可用 > 数据不全 > 有待办 > 已更新）。
    public static func agentStatus(for input: HomeCommandCenterInput) -> HomeAgentStatus {
        if input.hasBootstrapFailure { return .unavailable }
        if input.isLedgerIncomplete { return .degraded }
        if input.hasReview || input.hasPendingDecision || input.hasTodayItems { return .active }
        return .idle
    }

    /// 要渲染的区块，按设计文档顺序。**没有内容的区块不占位**；
    /// 今日简报永远在（安静状态由它自己说清楚，而不是用空卡片填满首页）。
    public static func sections(for input: HomeCommandCenterInput) -> [HomeSection] {
        var result: [HomeSection] = [.todayBrief]
        if input.hasVerifiedOutcome { result.append(.verifiedOutcome) }
        if input.hasReview || input.hasPendingDecision { result.append(.decisionInbox) }
        if input.hasWatchItems { result.append(.watchlist) }
        if input.hasSafeToSpend { result.append(.safeToSpend) }
        if input.hasRecentActivity { result.append(.recentActivity) }
        return result
    }

    /// 安静状态的文案：有可比基线才敢说"没有需要你处理的事"；否则如实说"还在积累"。
    public static func quietCopy(hasComparableBaseline: Bool) -> String {
        hasComparableBaseline
            ? "本月节奏在预期内，没有需要你处理的事。"
            : "账本正在积累中。记满一个完整月后，我就能发现你的异常、趋势和目标偏离。"
    }

    /// 决策收件箱的注意力预算：主 1 张 + 次 2 张（INV-19/23 注意力预算）。
    /// `hidden` = 被折叠的条数（UI 显示"还有 N 条"）。
    public static func inboxBudget(
        primaryCount: Int, secondaryCount: Int
    ) -> (primary: Int, secondary: Int, hidden: Int) {
        // 先夹到非负再相减：Int.min - 1 会溢出 trap。
        let primaryClamped = max(0, primaryCount)
        let secondaryClamped = max(0, secondaryCount)
        let p = min(primaryClamped, 1)
        let s = min(secondaryClamped, 2)
        let (hidden, overflow) = (primaryClamped - p).addingReportingOverflow(secondaryClamped - s)
        return (p, s, overflow ? Int.max : hidden)
    }
}
