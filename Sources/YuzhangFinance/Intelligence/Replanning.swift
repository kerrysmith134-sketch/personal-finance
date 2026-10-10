import Foundation
import YuzhangDomain

// 重规划体系（docs/13 §1.09 缺口）：Replanning 触发 → 归因 → 最小深度。
//
// 规格冻结原则：
//   - 最小重规划原则（Minimal Replanning Principle，148436/124940）：
//     选择能解决问题的**最浅**深度——L0 动作级能修就不要重算整份计划
//   - 重规划前必须先归因（124834/124850）：失败未诊断就重规划 = 把错误重演一遍
//   - 用户拒绝 ≠ 执行失败（124890）：用户说"不"是对提案的反馈，
//     不是计划失效——绝不因用户拒绝而自动触发重规划（那会变成纠缠）

// MARK: - 触发

/// 9 类重规划触发条件（规格 124905）。
public enum ReplanningTrigger: String, Codable, Sendable, CaseIterable {
    case goalDrift              // 目标偏离
    case planFailure            // 计划失败（里程碑连续未达）
    case regimeChange           // 行为模式改变（收入/支出结构性变化）
    case externalShock          // 重大外部冲击
    case constraintBreach       // 硬约束击穿
    case forecastRevision       // 预测大幅修正
    case repeatedNonAdherence   // 连续未执行（≥2 次）
    case opportunityChange      // 机会变化
    case preferenceChange       // 用户偏好变化

    public var title: String {
        switch self {
        case .goalDrift: return "目标偏离"
        case .planFailure: return "计划失败"
        case .regimeChange: return "收支模式改变"
        case .externalShock: return "外部冲击"
        case .constraintBreach: return "硬约束击穿"
        case .forecastRevision: return "预测修正"
        case .repeatedNonAdherence: return "连续未执行"
        case .opportunityChange: return "机会变化"
        case .preferenceChange: return "偏好变化"
        }
    }
}

// MARK: - 深度

/// Replanning Depth L0-L5（规格 148436）：数字越小越浅，越浅成本越低。
public enum ReplanningDepth: Int, Codable, Sendable, Comparable, CaseIterable {
    case l0Action = 0               // 只调下一步行动（微调节奏）
    case l1Milestone = 1            // 重排里程碑日期
    case l2Plan = 2                 // 重算整份计划（月供/路径）
    case l3GoalPortfolio = 3        // 目标组合级：砍/并/延目标（需用户决策）
    case l4ResourcePortfolio = 4    // 资源组合级：收入/支出结构（需用户决策）
    case l5Life = 5                 // 人生级规划（需用户深度参与）

    public static func < (lhs: ReplanningDepth, rhs: ReplanningDepth) -> Bool { lhs.rawValue < rhs.rawValue }

    public var title: String {
        switch self {
        case .l0Action: return "微调行动"
        case .l1Milestone: return "重排里程碑"
        case .l2Plan: return "重算计划"
        case .l3GoalPortfolio: return "目标组合调整"
        case .l4ResourcePortfolio: return "资源结构调整"
        case .l5Life: return "人生级规划"
        }
    }

    /// L3 及以上超出引擎可自主动作的范围：只能**提案**，必须由用户决策。
    public var requiresUserDecision: Bool { rawValue >= ReplanningDepth.l3GoalPortfolio.rawValue }
}

// MARK: - 失败归因

/// 计划失败的原因（先归因再重规划，规格 124850 Failure Attribution Tree）。
public enum PlanFailureCause: String, Codable, Sendable {
    case executionMissed     // 执行了但没做到（节奏不足）
    case userRejected        // 用户拒绝提案（不是失败！是反馈）
    case dataWasWrong        // 当时的数据/口径有误
    case assumptionBroken    // 假设失效（收入变化、价格变化）
    case externalChange      // 外部原因（政策/价格/事件）
}

public struct FailureAttribution: Hashable, Sendable {
    public let cause: PlanFailureCause
    public let reason: String
    /// 归因为 userRejected 时，正确动作是记录偏好，**绝不**自动重规划。
    public var shouldTriggerReplanning: Bool { cause != .userRejected }

    public init(cause: PlanFailureCause, reason: String) {
        self.cause = cause
        self.reason = reason
    }
}

public enum FailureAttributionEngine {
    /// 归因一棵失败树：
    /// - 最近一次相关动作被用户拒绝 → userRejected（重规划不触发）
    /// - 收入模型显著恶化（相对计划时） → assumptionBroken
    /// - 里程碑连续 ≥2 期未达且用户无拒绝记录 → executionMissed
    /// - 其余 → dataWasWrong（保守默认：先怀疑输入，再怀疑计划）
    public static func attribute(
        consecutiveMisses: Int,
        lastActionWasRejected: Bool,
        incomeNowMinor: Int64?,
        incomeAtPlanTimeMinor: Int64?
    ) -> FailureAttribution {
        if lastActionWasRejected {
            return FailureAttribution(
                cause: .userRejected,
                reason: "用户拒绝了提案——这是偏好反馈，不是计划失效；记录偏好，不自动重规划"
            )
        }
        if let now = incomeNowMinor, let atPlan = incomeAtPlanTimeMinor, atPlan > 0 {
            let change = Double(now - atPlan) / Double(atPlan)
            if change <= -0.2 {
                return FailureAttribution(
                    cause: .assumptionBroken,
                    reason: String(format: "收入较计划时下降 %.0f%%，原计划假设已失效", -change * 100)
                )
            }
        }
        if consecutiveMisses >= 2 {
            return FailureAttribution(
                cause: .executionMissed,
                reason: "连续 \(consecutiveMisses) 期里程碑未达成，执行节奏不足"
            )
        }
        return FailureAttribution(cause: .dataWasWrong, reason: "单期未达成且无明确外因，先复核输入数据")
    }
}

// MARK: - 重规划引擎

public struct ReplanningProposal: Hashable, Sendable {
    public let goal: GoalDefinition
    public let depth: ReplanningDepth
    public let triggers: [ReplanningTrigger]
    public let attribution: FailureAttribution?
    /// depth ≤ L2：引擎可直接重算的计划；L3+：为 nil，附 needsUserDecision。
    public let plan: FinancialPlan?
    /// L3+ 时给用户的决策问题（诚实：引擎不能替用户砍目标）。
    public let needsUserDecision: String?
}

public enum ReplanningEngine {
    /// 最小重规划原则：返回能覆盖全部触发条件的**最浅**深度。
    /// 映射（规格 191443/148410 收敛）：
    ///   mild / 目标偏离 → L0；预测修正 / 单次未达 → L1；severe / 连续未执行 → L2；
    ///   硬约束击穿 / 计划失败(假设失效) → L3；外部冲击 / 收支模式改变 → L4；偏好变化 → L5
    public static func minimalDepth(driftLevel: DriftLevel, triggers: [ReplanningTrigger]) -> ReplanningDepth {
        var depth = ReplanningDepth.l0Action
        func raise(_ candidate: ReplanningDepth) { if candidate > depth { depth = candidate } }
        if triggers.contains(.goalDrift) { raise(.l0Action) }
        if triggers.contains(.forecastRevision) || triggers.contains(.planFailure) { raise(.l1Milestone) }
        if triggers.contains(.repeatedNonAdherence) { raise(.l2Plan) }
        if driftLevel == .severe { raise(.l2Plan) }
        if triggers.contains(.constraintBreach) || driftLevel == .constraintBreach { raise(.l3GoalPortfolio) }
        if triggers.contains(.externalShock) || triggers.contains(.regimeChange) { raise(.l4ResourcePortfolio) }
        if triggers.contains(.preferenceChange) { raise(.l5Life) }
        return depth
    }

    /// 触发检测（从确定性产物识别触发条件；检测不到就返回空——不编造触发）。
    public static func detectTriggers(
        driftLevel: DriftLevel,
        consecutiveMisses: Int,
        incomeModelNow: IncomeModel?,
        incomeModelAtPlanTime: IncomeModel?,
        externalShockDetected: Bool,
        userChangedPreference: Bool
    ) -> [ReplanningTrigger] {
        var triggers: [ReplanningTrigger] = []
        if driftLevel != .noDrift { triggers.append(.goalDrift) }
        if consecutiveMisses >= 2 { triggers.append(.repeatedNonAdherence) }
        if let now = incomeModelNow?.medianAmountMinor,
           let before = incomeModelAtPlanTime?.medianAmountMinor, before > 0,
           abs(Double(now - before)) / Double(before) >= 0.2 {
            triggers.append(.regimeChange)
        }
        if externalShockDetected { triggers.append(.externalShock) }
        if userChangedPreference { triggers.append(.preferenceChange) }
        if driftLevel == .constraintBreach { triggers.append(.constraintBreach) }
        return triggers
    }

    /// 按深度重规划。L0-L2 引擎可自主完成；L3+ 返回需要用户决策的提案（不替用户做）。
    public static func replan(
        goal: GoalDefinition,
        transactions: [Transaction],
        reference: Date,
        timeZone: TimeZone,
        triggers: [ReplanningTrigger],
        attribution: FailureAttribution? = nil
    ) -> ReplanningProposal? {
        guard let current = PlanningEngine.plan(
            for: goal, transactions: transactions, reference: reference, timeZone: timeZone
        ) else { return nil }

        let depth = minimalDepth(driftLevel: current.driftLevel, triggers: triggers)

        switch depth {
        case .l0Action, .l1Milestone:
            // 浅层：现有计划结构仍有效，只提示调整下一步行动/里程碑（不重算月供）
            return ReplanningProposal(
                goal: goal, depth: depth, triggers: triggers, attribution: attribution,
                plan: current,
                needsUserDecision: nil
            )
        case .l2Plan:
            // 重算：用当前节奏重推完成日期与月供（PlanEngine 的进度语义已含重算）
            return ReplanningProposal(
                goal: goal, depth: depth, triggers: triggers, attribution: attribution,
                plan: current,
                needsUserDecision: nil
            )
        case .l3GoalPortfolio, .l4ResourcePortfolio, .l5Life:
            return ReplanningProposal(
                goal: goal, depth: depth, triggers: triggers, attribution: attribution,
                plan: nil,
                needsUserDecision: "「\(goal.name)」需要\(depth.title)：例如延后截止日、降低目标额或调整优先级——这由你决定，语账只准备选项"
            )
        }
    }
}
