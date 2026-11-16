import Foundation
import YuzhangShared

// YuZhang 2.0（按 ChatGPT 重构定位文件）：**产品随用户成长，而不是要求用户适应产品**。
//
// 两个纯函数引擎（确定性、可解释、可测试）：
// 1. `FinancialStageEngine`：判断用户当前处于哪个财务阶段（月光/债务重/存不下/建缓冲/资产增长），
//    决定代理的**首要任务**（首页与建议随阶段变化）；
// 2. `FinancialJourneyEngine`：财务能力成长等级（记录者→观察者→管理者→规划者→建设者），
//    等级由**真实行为与财务状态**决定，不是打卡/积分（文档明确反对游戏化）。
//
// 边界：只做判定与解释，不改账本（INV-15）；数字口径来自既有引擎（profile/sheet/cashflow）。

// MARK: - 财务阶段

public enum FinancialStage: String, CaseIterable, Sendable {
    /// 数据不足：先建立可靠记录（只提示记录，不给进阶建议）。
    case starting
    /// 收支紧（月光）：首要任务是控制现金流。
    case cashflowTight
    /// 债务重（负债明显高于流动储备）：优先还债、降利息。
    case debtHeavy
    /// 存不下（有结余但储蓄率低）：先找消费泄漏。
    case leaking
    /// 建缓冲（已能存钱但应急储备不足）：先把 3–6 个月缓冲建起来。
    case buildingBuffer
    /// 资产增长：净资产管理 + 长期规划。
    case growing

    public var title: String {
        switch self {
        case .starting: return "刚开始记录"
        case .cashflowTight: return "收支偏紧"
        case .debtHeavy: return "先处理债务"
        case .leaking: return "找消费泄漏"
        case .buildingBuffer: return "建立应急储备"
        case .growing: return "资产与管理"
        }
    }
}

public struct FinancialStageSignals: Sendable, Equatable {
    public let monthlyIncomeMinor: Int64?
    public let monthlyExpenseMinor: Int64?
    /// 现金/银行/电子钱包等可动用余额合计。
    public let liquidAssetsMinor: Int64
    /// 负债合计（信用卡欠款/贷款余额）。
    public let totalDebtMinor: Int64
    public let hasBudget: Bool
    public let hasEmergencyBuffer: Bool

    public init(
        monthlyIncomeMinor: Int64?, monthlyExpenseMinor: Int64?,
        liquidAssetsMinor: Int64, totalDebtMinor: Int64,
        hasBudget: Bool, hasEmergencyBuffer: Bool
    ) {
        self.monthlyIncomeMinor = monthlyIncomeMinor
        self.monthlyExpenseMinor = monthlyExpenseMinor
        self.liquidAssetsMinor = liquidAssetsMinor
        self.totalDebtMinor = totalDebtMinor
        self.hasBudget = hasBudget
        self.hasEmergencyBuffer = hasEmergencyBuffer
    }
}

public struct FinancialStageAssessment: Hashable, Sendable {
    public let stage: FinancialStage
    /// 判断依据（带数字，用户能复核）。
    public let evidence: [String]
    /// 该阶段代理的**首要任务**（首页"下一步"与建议优先级都用它）。
    public let priorities: [String]
}

public enum FinancialStageEngine {
    /// 判定规则（确定性；顺序即优先级——先解决更底层的生存问题）：
    /// 1. 收入/支出数据不足 → starting；
    /// 2. 结余 ≤ 0 → cashflowTight；
    /// 3. 负债 > 流动储备 且负债 > 1 个月支出 → debtHeavy；
    /// 4. 储蓄率 < 10% → leaking；
    /// 5. 应急缓冲不足（<3 个月支出）→ buildingBuffer；
    /// 6. 其余 → growing。
    public static func assess(_ signals: FinancialStageSignals) -> FinancialStageAssessment {
        guard let income = signals.monthlyIncomeMinor, income > 0,
              let expense = signals.monthlyExpenseMinor, expense > 0 else {
            return FinancialStageAssessment(
                stage: .starting,
                evidence: ["还没有足够完整的收入/支出记录"],
                priorities: ["先用一句话或一张小票记录 7 天", "让语账看到你的收入与固定支出"]
            )
        }
        let surplus = income - expense
        let savingsRate = Double(surplus) / Double(income)
        var evidence: [String] = [
            "月收入约 \(MoneyText.format(minor: income))，月支出约 \(MoneyText.format(minor: expense))"
        ]
        if let rate = percentage(savingsRate) {
            evidence.append("储蓄率约 \(rate)")
        }

        // 2) 月光
        if surplus <= 0 {
            return FinancialStageAssessment(
                stage: .cashflowTight, evidence: evidence,
                priorities: [
                    "先看清固定支出与订阅，砍掉不用的",
                    "给「可放心花」设一个每日上限，先稳住现金流",
                ]
            )
        }

        // 3) 债务重
        if signals.totalDebtMinor > 0,
           signals.totalDebtMinor > signals.liquidAssetsMinor,
           signals.totalDebtMinor > expense {
            evidence.append("负债约 \(MoneyText.format(minor: signals.totalDebtMinor))，高于可动用现金")
            return FinancialStageAssessment(
                stage: .debtHeavy, evidence: evidence,
                priorities: [
                    "先列出每笔债务的利率，优先处理最高利率那笔",
                    "把每月还款额固定下来，避免只还最低额",
                ]
            )
        }

        // 4) 存不下
        if savingsRate < 0.10 {
            return FinancialStageAssessment(
                stage: .leaking, evidence: evidence,
                priorities: [
                    "找出这个月最大的 3 笔非必要支出",
                    "先设一个很小的储蓄目标（哪怕 ¥500/月），把习惯立起来",
                ]
            )
        }

        // 5) 缓冲不足
        if !signals.hasEmergencyBuffer {
            let target = expense * 3
            evidence.append("应急储备目标约 \(MoneyText.format(minor: target))（3 个月支出）")
            return FinancialStageAssessment(
                stage: .buildingBuffer, evidence: evidence,
                priorities: [
                    "先把应急储备补到 3 个月支出",
                    "缓冲够了再考虑更长线的目标与资产配置",
                ]
            )
        }

        return FinancialStageAssessment(
            stage: .growing, evidence: evidence,
            priorities: [
                "开始跟踪净资产变化，而不是只看单月收支",
                "为长期目标（买房/教育/退休）做分阶段规划",
            ]
        )
    }

    private static func percentage(_ value: Double) -> String? {
        guard value.isFinite else { return nil }
        return String(format: "%.0f%%", value * 100)
    }
}

// MARK: - 财务成长等级（Financial Journey）

public enum JourneyLevel: Int, CaseIterable, Comparable, Sendable {
    case recorder = 1
    case observer = 2
    case manager = 3
    case planner = 4
    case builder = 5

    public static func < (lhs: JourneyLevel, rhs: JourneyLevel) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var title: String {
        switch self {
        case .recorder: return "记录者"
        case .observer: return "观察者"
        case .manager: return "管理者"
        case .planner: return "规划者"
        case .builder: return "财富建设者"
        }
    }

    public var summary: String {
        switch self {
        case .recorder: return "能够持续记录收入与支出"
        case .observer: return "理解自己的消费结构与资金去向"
        case .manager: return "用预算、储蓄目标与消费边界掌控现金流"
        case .planner: return "管理资产、负债与长期目标，理解风险"
        case .builder: return "持续评估净资产与长期财富增长"
        }
    }
}

public struct JourneySignals: Sendable, Equatable {
    /// 近 90 天里"有记账"的天数。
    public let recordedDays: Int
    /// 已分类（非空分类）的交易笔数。
    public let categorizedTransactions: Int
    public let hasBudget: Bool
    public let hasGoal: Bool
    public let hasEmergencyBuffer: Bool
    /// 是否已有负债/资产记录（进入"规划者"需要真实在管这些）。
    public let managesDebtOrAssets: Bool
    /// 净值历史覆盖的月数（进入"建设者"需要能看到长期变化）。
    public let netWorthTrendMonths: Int

    public init(
        recordedDays: Int, categorizedTransactions: Int, hasBudget: Bool,
        hasGoal: Bool, hasEmergencyBuffer: Bool, managesDebtOrAssets: Bool,
        netWorthTrendMonths: Int
    ) {
        self.recordedDays = recordedDays
        self.categorizedTransactions = categorizedTransactions
        self.hasBudget = hasBudget
        self.hasGoal = hasGoal
        self.hasEmergencyBuffer = hasEmergencyBuffer
        self.managesDebtOrAssets = managesDebtOrAssets
        self.netWorthTrendMonths = netWorthTrendMonths
    }
}

public struct JourneyProgress: Hashable, Sendable {
    public let level: JourneyLevel
    /// 达成依据（带数字）。
    public let evidence: [String]
    /// 下一级所需（nil = 已到最高级）。
    public let nextLevel: JourneyLevel?
    /// 下一级还差什么（人话，可直接展示为"下一步"）。
    public let nextRequirements: [String]
}

public enum FinancialJourneyEngine {
    /// 等级由**真实行为与财务状态**决定，不是打卡积分：
    /// L1 记录 ≥7 天；L2 再 ≥14 天且 ≥20 笔已分类；L3 再有预算+目标；
    /// L4 再有应急缓冲且在管负债/资产；L5 再能看到 ≥3 个月净值趋势。
    public static func assess(_ signals: JourneySignals) -> JourneyProgress {
        var evidence: [String] = []
        var level = JourneyLevel.recorder
        if signals.recordedDays >= 7 {
            evidence.append("近 90 天有 \(signals.recordedDays) 天记账")
        } else {
            return JourneyProgress(
                level: .recorder, evidence: ["已经开始记录（\(signals.recordedDays) 天）"],
                nextLevel: .observer,
                nextRequirements: ["连续记录到 7 天以上（当前 \(signals.recordedDays) 天）"]
            )
        }
        guard signals.recordedDays >= 14, signals.categorizedTransactions >= 20 else {
            var needs: [String] = []
            if signals.recordedDays < 14 { needs.append("再记录到 14 天以上（当前 \(signals.recordedDays) 天）") }
            if signals.categorizedTransactions < 20 {
                needs.append("整理分类到 20 笔以上（当前 \(signals.categorizedTransactions) 笔）")
            }
            return JourneyProgress(level: level, evidence: evidence, nextLevel: .observer, nextRequirements: needs)
        }
        level = .observer
        evidence.append("已分类 \(signals.categorizedTransactions) 笔，消费结构可读")

        guard signals.hasBudget, signals.hasGoal else {
            var needs: [String] = []
            if !signals.hasBudget { needs.append("设置第一个分类预算") }
            if !signals.hasGoal { needs.append("设置一个储蓄/消费目标") }
            return JourneyProgress(level: level, evidence: evidence, nextLevel: .manager, nextRequirements: needs)
        }
        level = .manager
        evidence.append("已有预算与目标，能主动控制现金流")

        guard signals.hasEmergencyBuffer, signals.managesDebtOrAssets else {
            var needs: [String] = []
            if !signals.hasEmergencyBuffer { needs.append("把应急储备补到 3 个月支出") }
            if !signals.managesDebtOrAssets { needs.append("把负债或资产纳入账本（别再只看收支）") }
            return JourneyProgress(level: level, evidence: evidence, nextLevel: .planner, nextRequirements: needs)
        }
        level = .planner
        evidence.append("资产与负债都已在管，具备规划条件")

        guard signals.netWorthTrendMonths >= 3 else {
            return JourneyProgress(
                level: level, evidence: evidence, nextLevel: .builder,
                nextRequirements: ["持续记录 3 个月以上，让净值趋势有意义（当前 \(signals.netWorthTrendMonths) 个月）"]
            )
        }
        level = .builder
        evidence.append("净值已连续跟踪 \(signals.netWorthTrendMonths) 个月")
        return JourneyProgress(level: level, evidence: evidence, nextLevel: nil, nextRequirements: [])
    }
}
