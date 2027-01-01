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

    public static let modelVersion = "personal-model-v2"

    // MARK: 置信度的统计口径（审计 §二.3：置信度必须来自统计证据）

    /// 标准正态 CDF。Welch t / 单边比例检验都用它的正态近似——小样本下偏乐观，
    /// 所以再乘一个样本量因子兜底（见 `sampleFactor`）。
    static func normalCDF(_ x: Double) -> Double {
        0.5 * (1 + erf(x / 2.0.squareRoot()))
    }

    /// 样本量因子 n/(n+k)：k 个样本时 0.5；样本越多越接近 1。没有它，3 个样本也能拿到 0.99。
    static func sampleFactor(_ n: Int, half: Double = 8) -> Double {
        Double(max(0, n)) / (Double(max(0, n)) + half)
    }

    /// 周末模式的置信度：窗口内按日汇总支出，周末日 vs 工作日做 Welch t（单边）。
    /// 返回 nil = 证据不足（窗口内周末日 < 3 个、工作日 < 5 个，或总样本 < 10）。
    static func weekendConfidence(
        expenses: [Transaction], window: DateInterval, timeZone: TimeZone
    ) -> (confidence: Double, weekendSamples: Int)? {
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        // 同一天多笔合并成"日总额"（否则一天刷 5 笔会被当成 5 个独立样本，置信度虚高）。
        var weekendByDay: [Date: Double] = [:], weekdayByDay: [Date: Double] = [:]
        var weekendSamples = 0
        for t in expenses where window.contains(t.occurredAt) {
            let day = calendar.startOfDay(for: t.occurredAt)
            let minor = Double(t.amount.minorUnits)
            if calendar.isDateInWeekend(day) {
                weekendByDay[day, default: 0] += minor; weekendSamples += 1
            } else {
                weekdayByDay[day, default: 0] += minor
            }
        }
        let weekendTotals = Array(weekendByDay.values), weekdayTotals = Array(weekdayByDay.values)
        guard weekendTotals.count >= 3, weekdayTotals.count >= 5,
              weekendTotals.count + weekdayTotals.count >= 10 else { return nil }
        func stats(_ xs: [Double]) -> (mean: Double, variance: Double) {
            let n = Double(xs.count)
            let mean = xs.reduce(0, +) / n
            let variance = xs.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / max(1, n - 1)
            return (mean, variance)
        }
        let w = stats(weekendTotals), d = stats(weekdayTotals)
        let seSquared = w.variance / Double(weekendTotals.count) + d.variance / Double(weekdayTotals.count)
        let t = seSquared <= 0 ? 8 : (w.mean - d.mean) / seSquared.squareRoot()
        let p = t <= 0 ? 0 : normalCDF(t)
        let n = weekendTotals.count + weekdayTotals.count
        return (min(0.95, p * sampleFactor(n)), weekendSamples)
    }

    /// 发薪后 7 天支出占比的置信度：观测占比 vs "明显偏高"的基准 35%（均匀分布下 7 天只占 ~23%）。
    /// 返回 nil = 窗口内支出不足 10 笔。
    static func postPaydayConfidence(sharePercent: Double, samples: Int) -> Double? {
        guard samples >= 10 else { return nil }
        let p = sharePercent / 100, p0 = 0.35
        let se = (p0 * (1 - p0) / Double(samples)).squareRoot()
        let z = se <= 0 ? 0 : (p - p0) / se
        let cdf = z <= 0 ? 0 : normalCDF(z)
        return min(0.9, cdf * sampleFactor(samples))
    }

    /// 收入规律置信度：按到账次数递增（3 次 ≈ 0.75，12 次 ≈ 0.9），半稳定收入打八折。
    static func incomeRegularityConfidence(occurrences: Int, reliability: IncomeModel.Reliability) -> Double {
        let n = Double(max(2, occurrences))
        let base = 0.5 + 0.5 * n / (n + 3)
        return min(0.95, base * (reliability == .salary ? 1 : 0.8))
    }

    /// 周期序列的**月均**金额（年付摊到月；此前直接把中位额相加，年付订阅被按全价计入）。
    public static func monthlyNormalized(_ series: RecurringSeries) -> Int64 {
        SafeInt64.convertingSaturating(Double(series.medianAmountMinor) * 30.0 / Double(max(1, series.intervalDays)))
    }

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

        // L2 行为模式：每条都带**窗口内**真实样本数与统计置信度。
        // 用户否决过（撤销）的 key 不再重新断言——同一组证据不能把用户收回的结论学回来。
        let revokedKeys = Set(memories.filter(\.isRevoked).map(\.key))
        let scope = 90
        let window = DateInterval(
            start: reference.addingTimeInterval(-Double(scope) * 86_400), end: reference
        )
        let windowExpenses = confirmed.filter {
            $0.type == .expense && $0.amount.currency == currency && window.contains($0.occurredAt)
        }
        var patterns: [BehavioralPattern] = []
        if let profile {
            if let weekend = profile.weekendIntensity, weekend >= 1.3, !revokedKeys.contains("pattern.spending.weekend"),
               let stat = weekendConfidence(expenses: windowExpenses, window: window, timeZone: timeZone) {
                patterns.append(BehavioralPattern(
                    key: "pattern.spending.weekend",
                    statement: String(format: "周末日均消费是工作日的 %.1f 倍（近 %d 天 %d 笔周末支出）", weekend, scope, stat.weekendSamples),
                    evidenceCount: stat.weekendSamples,
                    confidence: stat.confidence,
                    scopeDays: scope, lastObservedAt: reference
                ))
            }
            if let post = profile.postPayday7dSharePercent, post >= 50,
               !revokedKeys.contains("pattern.spending.postPayday"),
               let confidence = postPaydayConfidence(sharePercent: post, samples: windowExpenses.count) {
                patterns.append(BehavioralPattern(
                    key: "pattern.spending.postPayday",
                    statement: String(format: "发薪后 7 天花掉当月 %.0f%% 的支出（近 %d 天 %d 笔）", post, scope, windowExpenses.count),
                    evidenceCount: windowExpenses.count,
                    confidence: confidence,
                    scopeDays: scope, lastObservedAt: reference
                ))
            }
            if let top = profile.topMerchants.first, top.count >= 3, !revokedKeys.contains("pattern.merchant.top") {
                // 与第二名拉开差距才算"最大"；差距 1 笔时打八五折。
                let second = profile.topMerchants.dropFirst().first
                let margin = second.map { top.count - $0.count } ?? Int.max
                patterns.append(BehavioralPattern(
                    key: "pattern.merchant.top",
                    statement: "最大支出商户：\(top.name)（近 90 天 \(top.count) 笔）",
                    evidenceCount: top.count,
                    confidence: min(0.95, 0.4 + Double(top.count) / 20.0) * (margin >= 2 ? 1 : 0.85),
                    scopeDays: scope, lastObservedAt: reference
                ))
            }
        }
        if let income = incomeModel, income.reliability != .irregular, !revokedKeys.contains("pattern.income.regular") {
            patterns.append(BehavioralPattern(
                key: "pattern.income.regular",
                statement: String(format: "收入按约 %d 天周期规律到账（已观察到 %d 次）", income.medianIntervalDays, max(2, income.occurrences)),
                evidenceCount: max(2, income.occurrences),
                confidence: incomeRegularityConfidence(occurrences: income.occurrences, reliability: income.reliability),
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
        // **月均**口径：年付订阅摊到月（此前直接相加，¥1,200/年 被当成每月 ¥1,200）。
        let recurringTotal = recurring.filter { $0.currency == currency }
            .reduce(Int64(0)) { SafeInt64.adding($0, monthlyNormalized($1)) }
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
