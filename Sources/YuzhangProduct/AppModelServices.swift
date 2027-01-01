import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangAI

// AppModel 拆分·第二梯队（审计 P0「AppModel 分解应用服务」）。
//
// 第一梯队（2026-11-03）把三块可测 AI 逻辑下沉到了 Product（DailyInsightCache / ProposalDisposition /
// SmartCategorizationGate），AppModel 只留转发。这一梯队沿用同一范式：
//   · Ask 路由（决策 / 假设 / 债务 / 分析）——此前是 `ask()` 里一串 if，App target 没有测试入口；
//   · Agent 结果应用（内核答案 / 被防火墙拦 / 降级）——此前内联在云端路径里；
//   · 动作结果文案（批准 / 撤销 / 核对）——此前散在三个 AppModel 方法里的字符串拼接。
// 它们都是"给定输入 → 确定输出"的纯逻辑，放在 Product 才能被测；AppModel 退化为编排。

// MARK: - Ask 路由

/// 一个问题该走哪条路（Ask = 三路智能入口，冻结设计）。
public enum AskRoute: Equatable, Sendable {
    /// "该不该 / 选哪个" → DecisionEngine（给 A/B 选项）。
    case decision
    /// "如果…会怎样" → ScenarioEngine（需要已验证账本视图才算数）。
    case scenario(ScenarioQuestion)
    /// 贷款/债务 → AskEngine.debtAnswer（离线可答）。
    case debt
    /// 其余 → AskEngine 综合分析（+ 证据链）。
    case analysis
}

public enum AskRouter {
    /// 确定性路由，顺序即优先级：决策 > 假设 > 债务 > 分析。
    ///
    /// `hasVerifiedLedger`：没有已验证账本视图时，假设问题不能算（C-45：不拿残缺数据预测），
    /// 于是落到债务/分析——与此前内联实现的行为一致（simulate 返回 nil 就往下走）。
    public static func route(question: String, hasVerifiedLedger: Bool) -> AskRoute {
        if DecisionEngine.isDecisionQuestion(question) { return .decision }
        if hasVerifiedLedger, let (delta, horizon) = AskWhatIf.parse(question) {
            return .scenario(ScenarioQuestion(monthlyExpenseDeltaMinor: delta, horizonDays: horizon))
        }
        if AskEngine.debtAnswer(question: question) != nil { return .debt }
        return .analysis
    }
}

// MARK: - Agent 结果应用

/// 一轮 Agent 运行后，界面上该呈现什么。
public enum AgentOutcomePresentation: Equatable, Sendable {
    /// 内核组织了回答（数字全部来自工具输出，已过防火墙）。
    case kernelAnswer(answer: String, toolNames: [String])
    /// 工具跑了、但回答被防火墙拦下——如实告知，证据链仍在。
    case blocked(toolNames: [String])
    /// 没用上 AI：如实记录原因（区分"连不上/超时"与"问法没学会"），回落确定性解释。
    case degraded(reason: String)
}

public enum AgentOutcomeApplication {
    /// 从 `AgentTurn` + 运行轨迹决定呈现。优先 `fallbackReason`：它比 trace 的机器标识更具体
    ///（"运行时限 12s 已到"、"规划失败：…"），用户能看懂发生了什么。
    public static func presentation(for turn: AgentTurn, trace: AgentRuntimeTrace?) -> AgentOutcomePresentation {
        let toolNames = turn.toolCalls.map(\.tool)
        if turn.usedAI { return .kernelAnswer(answer: turn.answer, toolNames: toolNames) }
        if !toolNames.isEmpty { return .blocked(toolNames: toolNames) }
        return .degraded(reason: turn.fallbackReason ?? trace?.degradedReason ?? "原因未知")
    }
}

// MARK: - 动作结果文案

/// 动作（批准 / 撤销 / 核对）之后给用户的那句话。每句话都要如实：
/// "已办"只能说给 verified；结果未知要说"待核对"而不是"没完成"；撤销没成功不能说"已撤销"。
public enum ActionOutcomeCopy {
    public struct Notice: Equatable, Sendable {
        public let text: String
        public let isError: Bool
        public init(text: String, isError: Bool) {
            self.text = text
            self.isError = isError
        }
    }

    /// 用户点了"批准"之后。
    public static func approve(state: EnvelopeState, preview: String, failureReason: String?) -> Notice {
        switch state {
        case .verified:
            return Notice(text: "已办：\(preview)（可撤销）", isError: false)
        case .needsReview:
            // 改动可能已生效但没读回——不能说"没能完成"（那是撒谎），要让人去核对。
            return Notice(text: "已执行，但结果没能确认——请在首页核对这笔动作", isError: true)
        default:
            return Notice(text: "没能完成：\(failureReason ?? "原因未知")", isError: true)
        }
    }

    /// 用户点了"撤销"之后。
    public static func undo(revoked: Bool, preview: String) -> Notice {
        revoked
            ? Notice(text: "已撤销：\(preview)", isError: false)
            : Notice(text: "撤销未完成，请稍后重试", isError: true)
    }

    /// 用户对一个"待核对"动作做了结案之后。
    public static func resolve(state: EnvelopeState, preview: String) -> Notice {
        state == .verified
            ? Notice(text: "核对无误，已保留：\(preview)", isError: false)
            : Notice(text: "已记录：这笔改动未生效", isError: false)
    }

    /// 结案失败的那句话（区分"读回仍不过"与其它错误）。
    public static func resolveFailure(_ error: ActionRunnerError, message: String) -> String {
        if case .reconcileReadbackFailed(let reason) = error {
            return "没法确认它生效了（\(reason)）——可以稍后再试，或选择撤销"
        }
        return "核对失败：\(message)"
    }
}
