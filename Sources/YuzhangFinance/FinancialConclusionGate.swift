import Foundation

/// **财务结论发布门**：同一份财务状态，无论走 Safe-to-Spend、决策、情景还是 Agent，
/// 都必须经过同一套"能不能发布成确定结论"的判断。
///
/// 审计 P0-4 的核心缺口：此前每处各自决定"数据不全时怎么办"——
///   · Safe-to-Spend 把缺失项按 0 继续算（C-08）；
///   · 决策引擎在硬门失败时仍可能给出"买得起"（C-07）；
///   · Ask/Agent 对证据覆盖没有统一要求（C-12）；
/// 于是同一份不完整的账本，在不同入口得到互相矛盾的"确定性"结论。
///
/// 四档语义（与审计方案一致）：
///   · `verified`：事实完整且一致 → 可以给确定结论；
///   · `estimated`：结论依赖明确的估算 → 可以说，但必须标注"估算"；
///   · `provisional`：数据有缺口/被隔离过坏行 → 只能给暂定结论；
///   · `blocked`：关键输入不足 → **禁止**发布确定性结论或执行受限制的动作。
public enum FinancialConclusionGate {
    public enum Verdict: String, Hashable, Sendable, CaseIterable {
        case verified
        case estimated
        case provisional
        case blocked

        /// 是否允许把数字当成"事实"展示（不允许时只能给区间/暂定/拒绝）。
        public var allowsAssertiveNumbers: Bool { self == .verified }

        /// 是否允许给用户一个结论（false = 只能解释"为什么给不了"）。
        public var allowsAnyConclusion: Bool { self != .blocked }

        /// 需要挂在结论旁边的提示（nil = 无需额外提示）。
        public var disclosure: String? {
            switch self {
            case .verified: return nil
            case .estimated: return "含估算项，数字为近似值。"
            case .provisional: return "账本数据有缺口（部分记录未参与计算），以下为暂定结论。"
            case .blocked: return "账本数据不足或存在损坏，暂时不能给出确定结论。"
            }
        }
    }

    /// 由账本快照的完整性推导结论等级。
    public static func verdict(for completeness: FinancialSnapshot.Completeness) -> Verdict {
        switch completeness {
        case .complete: return .verified
        case .degraded: return .provisional
        case .unknown: return .blocked
        }
    }

    /// 结论本身还含"明确的估算项"时（如未来 30 天义务、日常节奏）降一档：
    /// verified → estimated，provisional 保持，blocked 保持。
    public static func downgradingForEstimate(_ verdict: Verdict) -> Verdict {
        verdict == .verified ? .estimated : verdict
    }

    /// 硬约束是否阻断了这个结论（INV-12：硬门失败不可被其它收益抵消）。
    public static func verdict(_ verdict: Verdict, blockedByHardGate: Bool) -> Verdict {
        blockedByHardGate ? .blocked : verdict
    }
}
