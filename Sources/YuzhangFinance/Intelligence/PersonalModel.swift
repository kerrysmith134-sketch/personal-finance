import Foundation
import YuzhangDomain
import YuzhangShared

// Personal Financial Model（规格 L3，docs/13 §1.04）——语账的「长期记忆」。
// 六层模型（Sprint 52 / 92 冻结）：
//   L0 Facts          收入/支出/账户/负债/目标/显式约束（显式约束 ≠ AI 推断）
//   L1 Financial State 见 BalanceSheet（净值/流动性/负债/健康度）
//   L2 Behavioral Patterns —— 必须带 Pattern + Evidence + Confidence + Recency + Scope
//   L3 Preferences     三级：显式（强）/ 行为（中）/ 推断（弱）
//   L4 Decision Model  偏好 / 决策模式 / 权衡模式 / 努力模式
//   L5 Predictive Model 收入稳定性/支出波动/储蓄行为/目标供款/周期承诺/支出弹性
//
// 本文件实现 L0/L2/L3/L4/L5 的可计算部分（L1 已由 BalanceSheetEngine 提供），
// 并把「什么可以成为记忆」这一判断交给 Learning Firewall（5 道 Gate）。

// MARK: - L0 Facts

public struct PersonalFacts: Hashable, Sendable {
    public let accountCount: Int
    public let transactionCount: Int
    public let firstTransactionAt: Date?
    public let observedDays: Int
    public let goalsCount: Int
    public let currency: CurrencyCode
}

// MARK: - L2 行为模式

public struct BehavioralPattern: Hashable, Sendable {
    /// 模式键（稳定标识，用于记忆持久化）。
    public let key: String
    public let statement: String
    public let evidenceCount: Int
    public let confidence: Double
    /// 观察窗口（天）。
    public let scopeDays: Int
    public let lastObservedAt: Date?
}

// MARK: - L3 偏好（三级）

public enum PreferenceTier: String, Sendable {
    case explicit     // 用户明确设定（强，AI 不得覆盖）
    case behavioral   // 重复行为确认（中，可被显式覆盖）
    case inferred     // 推断（弱，仅供参考）
}

public struct Preference: Hashable, Sendable {
    public let key: String
    public let statement: String
    public let tier: PreferenceTier
}

// MARK: - L4 决策模型

public struct DecisionModelLayer: Hashable, Sendable {
    /// 决策模式描述（如「倾向先储蓄后消费」）。
    public let decisionPattern: String?
    /// 权衡模式（如「周末愿意多花，工作日节制」）。
    public let tradeoffPattern: String?
    /// 努力模式（如「不愿手动分类，倾向让语账自动整理」）。
    public let effortPattern: String?
}

// MARK: - L5 预测模型

public struct PredictiveLayer: Hashable, Sendable {
    /// 收入稳定性 0…1（1 = 非常规律）。
    public let incomeStability: Double?
    /// 收入周期（天）。
    public let incomeIntervalDays: Int?
    /// 支出波动率（P90−P10）/ P50，越低越可预测。
    public let expenseVolatility: Double?
    /// 周期承诺（订阅 + 周期账单）月均金额。
    public let recurringCommitmentsMinor: Int64
    public let recurringCount: Int
    /// 目标月供合计。
    public let goalContributionMinor: Int64
    /// 支出弹性：周末日均 / 工作日日均（>1 表示可压缩空间在周末）。
    public let spendingElasticity: Double?
    /// 模型版本（可重放，INV-17）。
    public let modelVersion: String
}

// MARK: - 六层模型

public struct PersonalModel: Hashable, Sendable {
    public let facts: PersonalFacts
    public let patterns: [BehavioralPattern]
    public let preferences: [Preference]
    public let decisionModel: DecisionModelLayer
    public let predictive: PredictiveLayer
    /// 这份模型依据的**账本版本**（审计：每个行为判断必须可回答"依据哪版账本"）。
    /// 此前 build() 收到却忽略（`_ = ledgerVersion`）——模型无法追溯、账本变化后
    /// 也无从判断哪些结论需要重算。
    public let ledgerVersion: Int64

    public init(
        facts: PersonalFacts, patterns: [BehavioralPattern], preferences: [Preference],
        decisionModel: DecisionModelLayer, predictive: PredictiveLayer,
        ledgerVersion: Int64
    ) {
        self.facts = facts
        self.patterns = patterns
        self.preferences = preferences
        self.decisionModel = decisionModel
        self.predictive = predictive
        self.ledgerVersion = ledgerVersion
    }

    /// 显式偏好（AI 不得覆盖）。
    public var explicitPreferences: [Preference] { preferences.filter { $0.tier == .explicit } }

    /// 数据成熟阶段（规格：Day0 Facts / Day7 Basic / Day30 Initial / Day90 Usable / Day180+ Strong）。
    public var maturityStage: String {
        switch facts.observedDays {
        case ..<7: return "仅事实"
        case 7..<30: return "基础模式"
        case 30..<90: return "初步行为模型"
        case 90..<180: return "可用的个人模型"
        default: return "强校准"
        }
    }
}

public enum PersonalModelEngine {
    /// 周末 = 周六/周日（按注入时区）。
    static func isWeekend(_ date: Date, timeZone: TimeZone) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.isDateInWeekend(date)
    }

    public static let modelVersion = "personal-model-v1"

    /// 组装六层模型。全部输入为确定性产物（Ledger / RecurringEngine / IncomeModel / ForecastEngine / 画像）。
    public static func build(
        transactions: [Transaction],
        accounts: [Account],
        goals: [GoalDefinition],
        recurring: [RecurringSeries],
        incomeModel: IncomeModel?,
        forecast: ExpenseForecast?,
        profile: PersonalProfile?,
        memories: [MemoryItem],
        ledgerVersion: Int64,
        reference: Date,
        currency: CurrencyCode,
        timeZone: TimeZone
    ) -> PersonalModel {
        let confirmed = transactions.filter { $0.countsTowardTotals }
        let expenseDates = confirmed.filter { $0.type == .expense && $0.amount.currency == currency }
            .map(\.occurredAt).sorted()
        let observedDays = expenseDates.first.map { Int((reference.timeIntervalSince($0) / 86_400).rounded()) } ?? 0

        let facts = PersonalFacts(
            accountCount: accounts.count,
            transactionCount: confirmed.count,
            firstTransactionAt: expenseDates.first,
            observedDays: observedDays,
            goalsCount: goals.count,
            currency: currency
        )

        // L2 行为模式：来自画像引擎的确定性结论，逐条带证据数与置信度
        var patterns: [BehavioralPattern] = []
        if let profile {
            if let weekend = profile.weekendIntensity, weekend >= 1.3 {
                // 证据数 = 窗口内**真实**的周末支出笔数（不是 observedDays/7 的推导值——
                // 观察天数长但有效交易少时，旧公式会给出虚高的"证据"）。
                let weekendEvidence = confirmed.filter {
                    $0.type == .expense && Self.isWeekend($0.occurredAt, timeZone: timeZone)
                }.count
                patterns.append(BehavioralPattern(
                    key: "pattern.spending.weekend",
                    statement: String(format: "周末日均消费是工作日的 %.1f 倍", weekend),
                    evidenceCount: weekendEvidence,
                    confidence: min(0.95, 0.5 + Double(observedDays) / 180.0),
                    scopeDays: 90, lastObservedAt: reference
                ))
            }
            if let post = profile.postPayday7dSharePercent, post >= 50 {
                // 证据数 = 窗口内支出的**真实笔数**（发薪日精确定位需要逐笔收入日期，
                // 这里以窗口支出总数作为该模式的有效样本下界——诚实但不虚构）。
                let windowEvidence = confirmed.filter {
                    $0.type == .expense
                        && reference.timeIntervalSince($0.occurredAt) <= 90 * 86_400
                }.count
                patterns.append(BehavioralPattern(
                    key: "pattern.spending.postPayday",
                    statement: String(format: "发薪后 7 天花掉当月 %.0f%% 的支出", post),
                    evidenceCount: windowEvidence,
                    confidence: min(0.9, 0.4 + Double(observedDays) / 180.0),
                    scopeDays: 90, lastObservedAt: reference
                ))
            }
            if let top = profile.topMerchants.first, top.count >= 3 {
                patterns.append(BehavioralPattern(
                    key: "pattern.merchant.top",
                    statement: "最大支出商户：\(top.name)（\(top.count) 笔）",
                    evidenceCount: top.count,
                    confidence: min(0.95, 0.4 + Double(top.count) / 20.0),
                    scopeDays: 90, lastObservedAt: reference
                ))
            }
        }
        if let income = incomeModel, income.reliability != .irregular {
            patterns.append(BehavioralPattern(
                key: "pattern.income.regular",
                statement: "收入按约 \(income.medianIntervalDays) 天周期规律到账",
                evidenceCount: max(2, income.occurrences),
                confidence: income.reliability == .salary ? 0.9 : 0.65,
                scopeDays: 180, lastObservedAt: income.nextExpectedAt
            ))
        }

        // L3 偏好：记忆中已是偏好的取出来；行为模式不足以直接成为偏好（需 Firewall 通过）
        let preferences: [Preference] = memories.filter { $0.isActive }.compactMap { memory in
            switch memory.kind {
            case .explicitPreference, .userStatement:
                return Preference(key: memory.key, statement: memory.value, tier: .explicit)
            case .behavioralPattern:
                return Preference(key: memory.key, statement: memory.value, tier: .behavioral)
            case .inferredPreference:
                return Preference(key: memory.key, statement: memory.value, tier: .inferred)
            case .merchantMapping, .calibration:
                return nil
            }
        }

        // L4 决策模型：全部由行为证据支撑，无证据则为 nil（不编造）
        let weekendHigher = (profile?.weekendIntensity ?? 0) >= 1.3
        let decisionModel = DecisionModelLayer(
            decisionPattern: facts.goalsCount > 0 ? "已设定目标，倾向按目标约束消费" : nil,
            tradeoffPattern: weekendHigher ? "工作日节制、周末愿意多花" : nil,
            effortPattern: memories.contains { $0.key.hasPrefix("merchant.") && $0.isActive }
                ? "不愿逐笔分类，倾向让语账自动整理" : nil
        )

        // L5 预测模型
        let volatility: Double? = {
            guard let forecast, forecast.p50Minor > 0 else { return nil }
            return Double(forecast.p90Minor - forecast.p10Minor) / Double(forecast.p50Minor)
        }()
        let recurringTotal = recurring.filter { $0.currency == currency }
            .reduce(Int64(0)) { $0 + $1.medianAmountMinor }
        let goalMonthly = goals.reduce(Int64(0)) { sum, goal in
            sum + (GoalEngine.progress(goal: goal, transactions: transactions, reference: reference)
                .requiredMonthlyMinor ?? 0)
        }
        let predictive = PredictiveLayer(
            incomeStability: incomeModel.map { $0.reliability == .salary ? 0.9 : ($0.reliability == .semiStable ? 0.6 : 0.3) },
            incomeIntervalDays: incomeModel?.medianIntervalDays,
            expenseVolatility: volatility,
            recurringCommitmentsMinor: recurringTotal,
            recurringCount: recurring.filter { $0.currency == currency }.count,
            goalContributionMinor: goalMonthly,
            spendingElasticity: profile?.weekendIntensity,
            modelVersion: modelVersion
        )

        return PersonalModel(
            facts: facts, patterns: patterns, preferences: preferences,
            decisionModel: decisionModel, predictive: predictive,
            ledgerVersion: ledgerVersion
        )
    }
}

// MARK: - Learning Firewall（5 道 Gate，docs/13 §1.04）

public struct LearningCandidate: Hashable, Sendable {
    public let key: String
    public let value: String
    public let kind: MemoryKind
    /// 观察到的支持次数。
    public let evidenceCount: Int
    /// 观察到的总次数（一致性 = 支持 / 总）。
    public let observationCount: Int
    /// 是否来自用户显式陈述。
    public let isUserStated: Bool
    /// 若采纳，会影响的金额量级（用于评估收益）。
    public let materialityMinor: Int64
    /// 是否与某条显式偏好冲突。
    public let conflictsWithExplicit: Bool

    public init(
        key: String, value: String, kind: MemoryKind, evidenceCount: Int,
        observationCount: Int, isUserStated: Bool = false,
        materialityMinor: Int64 = 0, conflictsWithExplicit: Bool = false
    ) {
        self.key = key
        self.value = value
        self.kind = kind
        self.evidenceCount = evidenceCount
        self.observationCount = observationCount
        self.isUserStated = isUserStated
        self.materialityMinor = materialityMinor
        self.conflictsWithExplicit = conflictsWithExplicit
    }
}

public enum LearningGate: String, Sendable, CaseIterable {
    case evidence, consistency, conflict, risk, evaluation
}

public struct LearningGateResult: Hashable, Sendable {
    public let gate: LearningGate
    public let passed: Bool
    public let reason: String
}

public struct LearningDecision: Hashable, Sendable {
    public let accepted: Bool
    public let results: [LearningGateResult]
    public let confidence: Double

    public var rejectedReasons: [String] {
        results.filter { !$0.passed }.map(\.reason)
    }
}

/// Learning Firewall：学习可以改变分类/商户映射/预测校准/记忆候选，
/// 但不能改变 Ledger 真值 / 宪法 / 硬约束 / 权限（INV-15）。任何候选记忆必须过全部 5 道 Gate。
public enum LearningFirewall {
    public static let minEvidence = 3
    public static let minConsistency = 0.8
    public static let minMaterialityMinor: Int64 = 50_000   // ¥500

    /// 受保护领域：永远不会被「学习」改写。
    static let protectedPrefixes = ["ledger.", "constitution.", "permission.", "policy."]

    public static func evaluate(_ candidate: LearningCandidate) -> LearningDecision {
        var results: [LearningGateResult] = []

        // 1) Evidence：至少 N 次独立观察，或用户显式陈述
        let evidenceOK = candidate.isUserStated || candidate.evidenceCount >= minEvidence
        results.append(LearningGateResult(
            gate: .evidence, passed: evidenceOK,
            reason: evidenceOK ? "证据充足（\(candidate.evidenceCount) 次）" : "证据不足（\(candidate.evidenceCount) 次 < \(minEvidence)）"
        ))

        // 2) Consistency：观察一致率达标（防止把偶发当规律）
        let consistency = candidate.observationCount > 0
            ? Double(candidate.evidenceCount) / Double(candidate.observationCount) : 0
        let consistencyOK = candidate.isUserStated || consistency >= minConsistency
        results.append(LearningGateResult(
            gate: .consistency, passed: consistencyOK,
            reason: consistencyOK ? String(format: "一致率 %.0f%%", consistency * 100)
                                  : String(format: "一致率 %.0f%% 低于 %.0f%%", consistency * 100, minConsistency * 100)
        ))

        // 3) Conflict：与显式偏好冲突 → 显式优先（INV-11 用户纠正 ≠ 模型真值，但显式设定优先）
        let conflictOK = !candidate.conflictsWithExplicit
        results.append(LearningGateResult(
            gate: .conflict, passed: conflictOK,
            reason: conflictOK ? "无冲突" : "与你的显式设定冲突，以显式设定为准"
        ))

        // 4) Risk：受保护领域不可学习（学习不得反向修改下层事实）
        let riskOK = !protectedPrefixes.contains { candidate.key.hasPrefix($0) }
        results.append(LearningGateResult(
            gate: .risk, passed: riskOK,
            reason: riskOK ? "非受保护领域" : "受保护领域（账本/宪法/权限）不可被学习改写"
        ))

        // 5) Evaluation：收益足够（会影响决策）。用户显式陈述免检。
        let evaluationOK = candidate.isUserStated || candidate.materialityMinor >= minMaterialityMinor
        results.append(LearningGateResult(
            gate: .evaluation, passed: evaluationOK,
            reason: evaluationOK ? "影响足够显著" : "影响过小（< \(MoneyText.format(minor: minMaterialityMinor))），不值得记入长期记忆"
        ))

        let accepted = results.allSatisfy(\.passed)
        let confidence: Double = accepted
            ? min(0.95, 0.5 + Double(candidate.evidenceCount) / 20.0 + (candidate.isUserStated ? 0.3 : 0))
            : 0
        return LearningDecision(accepted: accepted, results: results, confidence: confidence)
    }

    /// 通过 Firewall 的候选转成记忆条目（被拒绝时返回 nil + 理由）。
    public static func toMemory(
        _ candidate: LearningCandidate, createdAt: Date, scopeDays: Int = 90
    ) -> (item: MemoryItem?, rejection: LearningDecision?) {
        let decision = evaluate(candidate)
        guard decision.accepted else { return (nil, decision) }
        let item = MemoryItem(
            kind: candidate.kind, key: candidate.key, value: candidate.value,
            source: candidate.isUserStated ? "user" : "learning",
            confidence: decision.confidence, evidenceCount: candidate.evidenceCount,
            scopeDays: scopeDays, createdAt: createdAt
        )
        return (item, nil)
    }
}
