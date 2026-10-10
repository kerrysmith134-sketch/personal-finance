import Foundation
import YuzhangDomain

// Personal Financial Model 的 14 模块分解（规格 192250）。
// 此前只有 IncomeModelEngine + 六层聚合（2/14）。本文件补齐其余 12 个模块。
//
// 全局原则：每个模块都是**确定性产物**（来自账本/引擎/干预回流），
// 数据不足时如实为 nil——宁缺毋假（"Pattern ≠ Personality"，模块是行为证据不是人设）。

// MARK: - 模块定义

/// 支出结构模型。
public struct ExpenseModelModule: Hashable, Sendable {
    public let monthlyAverageMinor: Int64
    public let weekendSharePercent: Double
    /// 支出集中度：Top3 分类占比（越高越集中）。
    public let top3CategorySharePercent: Double
    public let volatilityCV: Double
}

/// 现金缓冲模型。
public struct CashBufferModelModule: Hashable, Sendable {
    public let currentMinor: Int64
    public let targetMinor: Int64?
    /// 相对目标的覆盖比（nil = 未设目标）。
    public let coverageOfTarget: Double?
    public let liquidityDays: Int?
}

/// 储蓄行为模型。
public struct SavingsModelModule: Hashable, Sendable {
    public let currentRatePercent: Double?
    /// 近三个月储蓄率趋势（时间升序；不足三个月为空）。
    public let monthlyTrend: [Double]
    /// 稳定性：各月储蓄率的标准差（越低越稳定）。
    public let consistencyStdDev: Double?
}

/// 目标行为模型。
public struct GoalBehaviorModelModule: Hashable, Sendable {
    public let activeGoals: Int
    /// 全部目标的月供合计占月收入比（nil = 无收入数据）。
    public let contributionSharePercent: Double?
    public let onTrackCount: Int
}

/// 债务行为模型（无信用账户时为 nil——不假装有债务画像）。
public struct DebtBehaviorModelModule: Hashable, Sendable {
    public let outstandingMinor: Int64
    /// 负债/月支出比。
    public let debtToMonthlyExpense: Double?
}

/// 支出弹性模型：消费对「时间场景」的敏感度。
public struct SpendingElasticityModule: Hashable, Sendable {
    public let weekendIntensity: Double?
    public let postPaydayIntensity: Double?
}

/// 决策偏好模型（来自已通过防火墙的显式/行为记忆，不猜）。
public struct DecisionPreferenceModule: Hashable, Sendable {
    public let statements: [String]
}

/// 努力偏好模型：用户愿意为记账付出多少动作（来自学习映射与撤销记录的代理指标）。
public struct EffortPreferenceModule: Hashable, Sendable {
    /// 已接受的学习映射数（越多 → 越倾向让语账自动整理）。
    public let acceptedMappings: Int
    /// 撤销数（多 → 倾向手动掌控）。
    public let revokedMappings: Int
}

/// 风险偏好模型（行为代理：缓冲厚度 + 储蓄率，不问问卷）。
public struct RiskPreferenceModule: Hashable, Sendable {
    public enum Posture: String, Sendable { case conservative, balanced, aggressive, unknown }
    public let posture: Posture
    public let reason: String
}

/// 注意力偏好模型（来自干预结果回流——acted/dismissed 的真实比例）。
public struct AttentionPreferenceModule: Hashable, Sendable {
    public let resolvedInterventions: Int
    public let actedCount: Int
    public let dismissedCount: Int
    /// 采纳率（无回流样本时 nil）。
    public let acceptanceRate: Double?
}

/// 财务身份（确定性标签 + 理由；不是人设，是当前行为的快照描述）。
public struct FinancialIdentityModule: Hashable, Sendable {
    public enum Identity: String, Sendable {
        case saver = "储蓄优先型"
        case balanced = "收支平衡型"
        case spender = "即期消费型"
        case unknown = "观察中"
    }
    public let identity: Identity
    public let reason: String
}

/// 校准状态：预测引擎在「这个人身上」准不准（来自回测，不来自感觉）。
public struct CalibrationStateModule: Hashable, Sendable {
    public let modelVersion: String
    public let biasPercent: Double?
    public let coveragePercent: Double?
    /// |bias|<10% 且 coverage≥80% → 已校准。
    public var isCalibrated: Bool {
        if let bias = biasPercent, let coverage = coveragePercent {
            return abs(bias) < 10 && coverage >= 80
        }
        return false
    }
}

// MARK: - 构建器

public enum PersonalModelModulesBuilder {
    public struct Input: Sendable {
        public var transactions: [Transaction]
        public var categories: [CategoryRecord]
        public var accounts: [Account]
        public var balances: [AccountID: SignedAmount]
        public var goals: [(goal: GoalDefinition, progress: GoalProgress)]
        public var recurring: [RecurringSeries]
        public var monthlyIncomeMinor: Int64?
        public var bufferTargetMinor: Int64?
        public var sheet: BalanceSheet?
        public var profile: PersonalProfile?
        public var memories: [MemoryItem]
        /// 干预回流（acted/dismissed 比例的来源）。
        public var interventionOutcomes: [(outcome: String, at: Date)]
        public var forecastBacktest: ForecastEngine.ForecastBacktest?
        public var reference: Date
        public var timeZone: TimeZone

        public init(
            transactions: [Transaction], categories: [CategoryRecord], accounts: [Account],
            balances: [AccountID: SignedAmount],
            goals: [(goal: GoalDefinition, progress: GoalProgress)], recurring: [RecurringSeries],
            monthlyIncomeMinor: Int64?, bufferTargetMinor: Int64?, sheet: BalanceSheet?,
            profile: PersonalProfile?, memories: [MemoryItem],
            interventionOutcomes: [(outcome: String, at: Date)],
            forecastBacktest: ForecastEngine.ForecastBacktest?,
            reference: Date, timeZone: TimeZone
        ) {
            self.transactions = transactions
            self.categories = categories
            self.accounts = accounts
            self.balances = balances
            self.goals = goals
            self.recurring = recurring
            self.monthlyIncomeMinor = monthlyIncomeMinor
            self.bufferTargetMinor = bufferTargetMinor
            self.sheet = sheet
            self.profile = profile
            self.memories = memories
            self.interventionOutcomes = interventionOutcomes
            self.forecastBacktest = forecastBacktest
            self.reference = reference
            self.timeZone = timeZone
        }
    }

    private static func monthInterval(before reference: Date, monthsAgo: Int, calendar: Calendar) -> DateInterval {
        let thisMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: reference)) ?? reference
        let start = calendar.date(byAdding: .month, value: -monthsAgo, to: thisMonth) ?? reference
        let end = calendar.date(byAdding: .month, value: 1, to: start) ?? reference
        return DateInterval(start: start, end: min(end, reference))
    }

    public static func build(_ input: Input) -> [String: String] {
        var labels: [String: String] = [:]
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = input.timeZone
        let confirmed = input.transactions.filter { $0.financialStatus == .active && $0.workflowStatus == .confirmed }

        // ExpenseModel
        if let profile = input.profile, let avg = profile.monthlyAverageExpenseMinor {
            labels["ExpenseModel"] = """
            月均 ¥\(avg / 100) · Top3 占比 \(String(format: "%.0f", top3Share(input)))% · \
            波动 CV \(String(format: "%.2f", expenseCV(input, calendar: calendar)))
            """
        }

        // CashBufferModel
        if let sheet = input.sheet {
            let coverage = input.bufferTargetMinor.map { Double(sheet.liquidAssetsMinor) / Double($0) }
            labels["CashBufferModel"] = """
            流动性 ¥\(sheet.liquidAssetsMinor / 100) · \
            覆盖 \(sheet.liquidityDays.map { "\($0) 天" } ?? "未知")\
            \(coverage.map { String(format: " · 达底线目标 %.0f%%", $0 * 100) } ?? "")
            """
        }

        // SavingsModel（近三月趋势）
        let rates = (0..<3).reversed().compactMap { monthsAgo -> Double? in
            let interval = monthInterval(before: input.reference, monthsAgo: monthsAgo, calendar: calendar)
            let summary = SavingsEngine.summary(transactions: input.transactions, period: interval, currency: .cny)
            return summary.ratePercent
        }
        if rates.count >= 2 {
            let mean = rates.reduce(0.0, +) / Double(rates.count)
            let std = sqrt(rates.reduce(0.0) { $0 + pow($1 - mean, 2) } / Double(rates.count))
            labels["SavingsModel"] = "近\(rates.count)月储蓄率 \(rates.map { String(format: "%.0f%%", $0) }.joined(separator: " → ")) · 稳定度σ=\(String(format: "%.1f", std))"
        }

        // GoalBehaviorModel
        if !input.goals.isEmpty {
            let required = input.goals.compactMap { $0.progress.requiredMonthlyMinor }.reduce(Int64(0), +)
            let onTrack = input.goals.filter { $0.progress.status == .onTrack }.count
            let share = input.monthlyIncomeMinor.map { Double(required) / Double($0) * 100 }
            labels["GoalBehaviorModel"] = """
            \(input.goals.count) 个目标 · \(onTrack) 个在轨\
            \(share.map { String(format: " · 月供占收入 %.0f%%", $0) } ?? "")
            """
        }

        // DebtBehaviorModel（无信用账户 → 不产出）
        let creditOutstanding = input.accounts
            .filter { $0.type == .creditCard }
            .compactMap { input.balances[$0.id]?.minorUnits ?? $0.initialBalanceMinor }
            .filter { $0 < 0 }
            .reduce(Int64(0), +)
        if creditOutstanding > 0 {
            labels["DebtBehaviorModel"] = "信用卡未偿 ¥\(-creditOutstanding / 100)"
        }

        // SpendingElasticityModel
        if let profile = input.profile {
            var parts: [String] = []
            if let weekend = profile.weekendIntensity { parts.append("周末 \(String(format: "%.1f", weekend))×") }
            if let payday = profile.postPayday7dSharePercent { parts.append("发薪后占 \(String(format: "%.0f%%", payday))") }
            if !parts.isEmpty { labels["SpendingElasticityModel"] = parts.joined(separator: " · ") }
        }

        // DecisionPreferenceModel（显式/行为偏好记忆；无 → 不产出）
        let preferenceStatements = input.memories
            .filter { $0.isActive && ($0.kind == .explicitPreference || $0.kind == .behavioralPattern) }
            .map(\.value)
        if !preferenceStatements.isEmpty {
            labels["DecisionPreferenceModel"] = preferenceStatements.joined(separator: "；")
        }

        // EffortPreferenceModel
        let accepted = input.memories.filter { $0.isActive && $0.kind == .merchantMapping }.count
        let revoked = input.memories.filter { $0.kind == .merchantMapping && $0.isRevoked }.count
        if accepted + revoked > 0 {
            labels["EffortPreferenceModel"] = "接受自动分类 \(accepted) 项 · 撤销 \(revoked) 项"
        }

        // AttentionPreferenceModel（干预回流）
        let resolved = input.interventionOutcomes.filter { $0.outcome != nil }
        let acted = resolved.filter { $0.outcome == "acted" || $0.outcome == "explicitlyHelpful" }.count
        let dismissed = resolved.filter { $0.outcome == "dismissed" }.count
        if !resolved.isEmpty {
            labels["AttentionPreferenceModel"] =
                "已回应干预 \(resolved.count) 条 · 采纳 \(acted) · 不感兴趣 \(dismissed)"
        }

        // FinancialIdentity（储蓄率主导的快照标签）
        if let rate = input.profile?.savingsRatePercent {
            let identity: FinancialIdentityModule.Identity
            let reason: String
            if rate >= 30 { identity = .saver; reason = String(format: "储蓄率 %.0f%%，结余优先", rate) }
            else if rate >= 10 { identity = .balanced; reason = String(format: "储蓄率 %.0f%%，收支大体平衡", rate) }
            else { identity = .spender; reason = String(format: "储蓄率 %.0f%%，收入大多即期消化", rate) }
            labels["FinancialIdentity"] = "\(identity.rawValue)（\(reason)）"
        }

        // CalibrationState
        if let backtest = input.forecastBacktest {
            labels["CalibrationState"] = """
            \(ForecastEngine.modelVersion) · bias \(String(format: "%+.0f%%", backtest.biasPercent)) · \
            coverage \(String(format: "%.0f%%", backtest.coveragePercent)) · \
            \(abs(backtest.biasPercent) < 10 && backtest.coveragePercent >= 80 ? "已校准" : "未校准")
            """
        }

        return labels
    }

    static func top3Share(_ input: Input) -> Double {
        let interval = Self.monthInterval(before: input.reference, monthsAgo: 0, calendar: {
            var c = Calendar(identifier: .gregorian); c.timeZone = input.timeZone; return c
        }())
        let nameByID = Dictionary(uniqueKeysWithValues: input.categories.map { ($0.id, $0.name) })
        var byCategory: [String: Int64] = [:]
        for t in input.transactions where t.type == .expense && t.financialStatus == .active && t.workflowStatus == .confirmed {
            guard containsHalfOpen(t.occurredAt, interval) else { continue }
            let name = t.categoryID.flatMap { nameByID[$0] } ?? "其他"
            byCategory[name, default: 0] += t.amount.minorUnits
        }
        let total = byCategory.values.reduce(Int64(0), +)
        guard total > 0 else { return 0 }
        let top3 = byCategory.values.sorted(by: >).prefix(3).reduce(Int64(0), +)
        return Double(top3) / Double(total) * 100
    }

    static func expenseCV(_ input: Input, calendar: Calendar) -> Double {
        let interval = Self.monthInterval(before: input.reference, monthsAgo: 0, calendar: calendar)
        var daily: [Double] = []
        var day = calendar.startOfDay(for: interval.start)
        let end = calendar.startOfDay(for: input.reference)
        while day <= end {
            daily.append(0)
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? end
        }
        for t in input.transactions where t.type == .expense && t.financialStatus == .active && t.workflowStatus == .confirmed {
            guard containsHalfOpen(t.occurredAt, interval) else { continue }
            let idx = Int(calendar.startOfDay(for: t.occurredAt).timeIntervalSince(interval.start) / 86_400)
            if daily.indices.contains(idx) { daily[idx] += Double(t.amount.minorUnits) }
        }
        let n = Double(daily.count)
        guard n > 0 else { return 0 }
        let mean = daily.reduce(0, +) / n
        guard mean > 0 else { return 2 }
        let variance = daily.reduce(0.0) { $0 + pow($1 - mean, 2) } / n
        return sqrt(variance) / mean
    }
}
