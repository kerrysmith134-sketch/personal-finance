import Foundation
import YuzhangDomain

// Decision 的目标层级与分解置信度（docs/13 §1.08 两个剩余缺口）。
//
// O0-O9 目标层级（规格 205225）：层级数字越小优先级越高。
//   O0 安全 → O1 系统/合法 → O2 用户硬约束（宪法）→ O3 生存/流动性 → O4 债务义务
//   → O5 核心目标 → O6 风险偏好 → O7 生活方式 → O8 优化 → O9 便利
//
// INV-12（硬约束不可被 Utility 抵消）在这里编码为：
//   O0–O4 的任何失败 = 硬门（阻断），O5–O9 的失败只是权衡因素。
//   「现在买能省 50 块」（O9）永远不能抵消「会击穿最低现金缓冲」（O2）。

public enum ObjectiveLevel: Int, Codable, Sendable, Comparable, CaseIterable {
    case o0Safety = 0
    case o1System = 1
    case o2HardConstraint = 2
    case o3Liquidity = 3
    case o4Debt = 4
    case o5CoreGoals = 5
    case o6RiskPreference = 6
    case o7Lifestyle = 7
    case o8Optimization = 8
    case o9Convenience = 9

    public static func < (lhs: ObjectiveLevel, rhs: ObjectiveLevel) -> Bool { lhs.rawValue < rhs.rawValue }

    public var title: String {
        switch self {
        case .o0Safety: return "安全"
        case .o1System: return "系统"
        case .o2HardConstraint: return "硬约束"
        case .o3Liquidity: return "流动性"
        case .o4Debt: return "债务"
        case .o5CoreGoals: return "核心目标"
        case .o6RiskPreference: return "风险偏好"
        case .o7Lifestyle: return "生活方式"
        case .o8Optimization: return "优化"
        case .o9Convenience: return "便利"
        }
    }

    /// O0–O4 是硬门层级：失败即阻断，不可被任何更高层级的收益抵消（INV-12）。
    public var isHardGate: Bool { rawValue <= ObjectiveLevel.o4Debt.rawValue }
}

public struct ObjectiveCheck: Hashable, Sendable {
    public let level: ObjectiveLevel
    public let passed: Bool
    public let reason: String

    public init(level: ObjectiveLevel, passed: Bool, reason: String) {
        self.level = level
        self.passed = passed
        self.reason = reason
    }
}

public struct ObjectiveGateResult: Hashable, Sendable {
    public let blocked: Bool
    /// 阻断的最高优先级层级（blocked = nil 时无意义）。
    public let blockingLevel: ObjectiveLevel?
    public let reason: String?
}

public enum ObjectiveGate {
    /// 硬门评估：O0–O4 内任何失败 → 阻断（返回最高优先级的失败层级）；
    /// 仅 O5–O9 失败 → 不阻断（作为权衡因素进入建议理由）。
    public static func evaluate(_ checks: [ObjectiveCheck]) -> ObjectiveGateResult {
        let hardFailures = checks
            .filter { !$0.passed && $0.level.isHardGate }
            .sorted { $0.level < $1.level }
        if let blocking = hardFailures.first {
            return ObjectiveGateResult(
                blocked: true, blockingLevel: blocking.level,
                reason: "\(blocking.level.title)目标未满足：\(blocking.reason)（硬约束不可被其他收益抵消）"
            )
        }
        return ObjectiveGateResult(blocked: false, blockingLevel: nil, reason: nil)
    }
}

// MARK: - 分解置信度（规格 186990：置信度必须是分解的，不是单一数字）

public struct DecisionConfidence: Hashable, Sendable {
    public struct Component: Hashable, Sendable {
        public let name: String
        /// 0…1（1 = 该维度完全可信）。
        public let value: Double
        public let reason: String

        public init(name: String, value: Double, reason: String) {
            self.name = name
            self.value = value
            self.reason = reason
        }
    }

    public let components: [Component]

    public init(components: [Component]) {
        self.components = components
    }

    /// 最短板：决定这次建议可信度的维度（UI 展示这个，而不是展示一个笼统百分数）。
    public var limitingFactor: Component? {
        components.min { $0.value < $1.value }
    }
}

public enum DecisionConfidenceBuilder {
    /// 从确定性产物计算各置信维度。每一项都可解释、可追溯。
    public static func build(
        sufficiency: DecisionDataSufficiency,
        transactions: [Transaction],
        recurringCount: Int,
        dailyPace: Double,
        dailySigma: Double,
        currency: CurrencyCode,
        reference: Date
    ) -> DecisionConfidence {
        // 1) 数据充分度（D 分级 → 分数）
        let sufficiencyValue: Double
        let sufficiencyReason: String
        switch sufficiency {
        case .d0None: sufficiencyValue = 0.1; sufficiencyReason = "几乎没有可用数据"
        case .d1Minimal: sufficiencyValue = 0.3; sufficiencyReason = "数据极少"
        case .d2Limited: sufficiencyValue = 0.5; sufficiencyReason = "数据有限"
        case .d3Usable: sufficiencyValue = 0.7; sufficiencyReason = "数据可用"
        case .d4Strong: sufficiencyValue = 0.9; sufficiencyReason = "数据充分"
        }

        // 2) 历史覆盖：首笔支出距今越久，行为画像越可信（90 天封顶）
        let firstExpense = transactions
            .filter { $0.type == .expense && $0.financialStatus == .active && $0.workflowStatus == .confirmed }
            .map(\.occurredAt).min()
        let observedDays = firstExpense.map { reference.timeIntervalSince($0) / 86_400 } ?? 0
        let coverageValue = min(1.0, max(0, observedDays) / 90.0)
        let coverageReason = observedDays >= 90
            ? "已有 90 天以上消费历史"
            : String(format: "消费历史仅 %.0f 天（满 90 天更可信）", observedDays)

        // 3) 预测稳定度：日支出变异系数（σ/均值）越低越可预测
        let cv = dailyPace > 0 ? dailySigma / dailyPace : 2.0
        let stabilityValue = min(1.0, 1.0 / (1.0 + cv))
        let stabilityReason = String(format: "日支出波动约为均值的 %.1f 倍", cv)

        // 4) 义务可见度：已知周期义务越多，未来现金路径越可信
        let obligationValue = recurringCount >= 3 ? 0.9 : (recurringCount > 0 ? 0.7 : 0.4)
        let obligationReason = recurringCount > 0
            ? "已识别 \(recurringCount) 项周期义务"
            : "尚未识别周期义务，未来支出可能被低估"

        return DecisionConfidence(components: [
            DecisionConfidence.Component(name: "数据充分度", value: sufficiencyValue, reason: sufficiencyReason),
            DecisionConfidence.Component(name: "历史覆盖", value: coverageValue, reason: coverageReason),
            DecisionConfidence.Component(name: "预测稳定度", value: stabilityValue, reason: stabilityReason),
            DecisionConfidence.Component(name: "义务可见度", value: obligationValue, reason: obligationReason),
        ])
    }
}
