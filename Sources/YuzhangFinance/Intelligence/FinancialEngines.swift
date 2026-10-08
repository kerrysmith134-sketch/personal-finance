import Foundation
import YuzhangDomain

// L2/L4 财务智能引擎（冻结原则：Deterministic Core —— 所有数字由引擎算出，
// LLM 只做解释；「一切正常」是合法答案；禁止假精确）。

/// 半开区间判定 [start, end)：闭区间会在日槽边界把同一笔交易计入两天（实测 p50 翻倍）。
func containsHalfOpen(_ date: Date, _ interval: DateInterval) -> Bool {
    date >= interval.start && date < interval.end
}

// MARK: - Cashflow

public struct CashflowSummary: Hashable, Sendable {
    public let incomeMinor: Int64
    public let expenseMinor: Int64
    public let netMinor: Int64
    public let currency: CurrencyCode

    public init(incomeMinor: Int64, expenseMinor: Int64, currency: CurrencyCode) {
        self.incomeMinor = incomeMinor
        self.expenseMinor = expenseMinor
        self.netMinor = incomeMinor - expenseMinor
        self.currency = currency
    }
}

public enum CashflowEngine {
    /// 区间现金流：转账不计入收入/支出（Transfer Neutrality），只统计 active + confirmed。
    public static func cashflow(
        transactions: [Transaction],
        period: DateInterval,
        currency: CurrencyCode
    ) -> CashflowSummary {
        var income: Int64 = 0
        var expense: Int64 = 0
        for t in transactions where t.financialStatus == .active && t.workflowStatus == .confirmed {
            guard containsHalfOpen(t.occurredAt, period), t.amount.currency == currency, t.type != .transfer else { continue }
            switch t.type {
            case .income: income += t.amount.minorUnits
            case .expense: expense += t.amount.minorUnits
            case .refund: expense -= t.amount.minorUnits // 退款冲减支出
            case .transfer: break
            }
        }
        return CashflowSummary(incomeMinor: max(0, income), expenseMinor: max(0, expense), currency: currency)
    }
}

// MARK: - Spending（分类聚合 + 基线 + 贡献度）

public struct SpendingSlice: Hashable, Sendable {
    public let categoryName: String
    public let totalMinor: Int64
    public let count: Int
    public init(categoryName: String, totalMinor: Int64, count: Int) {
        self.categoryName = categoryName
        self.totalMinor = totalMinor
        self.count = count
    }
}

public enum SpendingEngine {
    public static func byCategory(
        transactions: [Transaction],
        categories: [CategoryRecord],
        period: DateInterval,
        currency: CurrencyCode
    ) -> [SpendingSlice] {
        let names = Dictionary(uniqueKeysWithValues: categories.map { ($0.id.rawValue, $0.name) })
        var buckets: [String: (total: Int64, count: Int)] = [:]
        for t in transactions where t.financialStatus == .active && t.workflowStatus == .confirmed {
            guard containsHalfOpen(t.occurredAt, period), t.amount.currency == currency,
                  t.type == .expense || t.type == .refund else { continue }
            let signed = t.type == .refund ? -t.amount.minorUnits : t.amount.minorUnits
            let name = t.categoryID.flatMap { names[$0.rawValue] } ?? "其他"
            let entry = buckets[name] ?? (0, 0)
            buckets[name] = (entry.total + signed, entry.count + 1)
        }
        return buckets
            .filter { $0.value.total > 0 }
            .map { SpendingSlice(categoryName: $0.key, totalMinor: $0.value.total, count: $0.value.count) }
            .sorted { $0.totalMinor > $1.totalMinor }
    }

    /// 与基线的对比：**按日均值折算**（period normalization，Sprint 88 要求），
    /// 「本月前 8 天」不能直接和完整上月比。
    public struct BaselineComparison: Hashable, Sendable {
        public let currentMinor: Int64
        public let baselineMinor: Int64
        /// 折算后当前区间（按基线同等天数放大/缩小）。
        public let normalizedCurrentMinor: Int64
        public let deltaMinor: Int64
        public let deltaPercent: Double
        public let baselineDays: Int
        public let currentDays: Int
    }

    public static func compareWithBaseline(
        transactions: [Transaction],
        current: DateInterval,
        baseline: DateInterval,
        currency: CurrencyCode
    ) -> BaselineComparison? {
        let currentDays = max(1, Int(current.duration / 86_400))
        let baselineDays = max(1, Int(baseline.duration / 86_400))
        var currentTotal: Int64 = 0
        var baselineTotal: Int64 = 0
        for t in transactions where t.financialStatus == .active && t.workflowStatus == .confirmed {
            guard t.amount.currency == currency, t.type == .expense else { continue }
            if containsHalfOpen(t.occurredAt, current) { currentTotal += t.amount.minorUnits }
            if containsHalfOpen(t.occurredAt, baseline) { baselineTotal += t.amount.minorUnits }
        }
        guard baselineTotal > 0 else { return nil } // 数据不足 → 不下结论（D 级数据充分性）
        let scale = Double(baselineDays) / Double(currentDays)
        let normalized = Int64((Double(currentTotal) * scale).rounded())
        let delta = normalized - baselineTotal
        let percent = Double(delta) / Double(baselineTotal) * 100
        return BaselineComparison(
            currentMinor: currentTotal,
            baselineMinor: baselineTotal,
            normalizedCurrentMinor: normalized,
            deltaMinor: delta,
            deltaPercent: percent,
            baselineDays: baselineDays,
            currentDays: currentDays
        )
    }

    /// 贡献度拆解：本月相对基线的增量，按分类归因（Correlation ≠ Causation —— 只说「贡献了 X%」，不归因动机）。
    /// 份额在**正贡献项**内归一化——下降的类别不抵消上升类别的归因（「主要来自」语义）。
    public struct ContributionSlice: Hashable, Sendable {
        public let categoryName: String
        public let deltaMinor: Int64
        public let sharePercent: Double
    }

    public static func contribution(
        transactions: [Transaction],
        categories: [CategoryRecord],
        current: DateInterval,
        baseline: DateInterval,
        currency: CurrencyCode
    ) -> [ContributionSlice] {
        let names = Dictionary(uniqueKeysWithValues: categories.map { ($0.id.rawValue, $0.name) })
        var deltas: [String: Int64] = [:]
        for t in transactions where t.financialStatus == .active && t.workflowStatus == .confirmed {
            guard t.amount.currency == currency, t.type == .expense else { continue }
            let name = t.categoryID.flatMap { names[$0.rawValue] } ?? "其他"
            if containsHalfOpen(t.occurredAt, current) { deltas[name, default: 0] += t.amount.minorUnits }
            if containsHalfOpen(t.occurredAt, baseline) { deltas[name, default: 0] -= t.amount.minorUnits }
        }
        let positive = deltas.filter { $0.value > 0 }
        let positiveTotal = positive.values.reduce(0, +)
        guard positiveTotal > 0 else { return [] }
        return positive
            .map { ContributionSlice(categoryName: $0.key, deltaMinor: $0.value, sharePercent: Double($0.value) / Double(positiveTotal) * 100) }
            .sorted { $0.deltaMinor > $1.deltaMinor }
    }
}

// MARK: - Safe-to-Spend（唯一公式，docs/01 §4 —— 禁止任何模块重发明）

public enum SafeToSpendEstimate: Hashable, Sendable {
    /// 六项输入齐全 → 精确值。
    case exact(Int64)
    /// 关键项齐全但缺次要项 → 近似值（展示为「约 ¥X」）。
    case approximate(Int64)
    /// 数据不足 → 「暂无法可靠估算」（诚实优于假精确）。
    case insufficientData
}

public struct SafeToSpendInput: Sendable {
    public var availableCashMinor: Int64?          // Available Cash（现金类账户余额）
    public var reliableExpectedIncomeMinor: Int64? // Reliable Expected Income（未来 30 天）
    public var expectedObligationsMinor: Int64?    // Expected Obligations（未来 30 天固定支出）
    public var requiredGoalContributionMinor: Int64?
    public var minimumCashBufferMinor: Int64?      // Constitution（用户认定绝不可跌破）
    public var riskAdjustmentMinor: Int64?

    public init(
        availableCashMinor: Int64? = nil,
        reliableExpectedIncomeMinor: Int64? = nil,
        expectedObligationsMinor: Int64? = nil,
        requiredGoalContributionMinor: Int64? = nil,
        minimumCashBufferMinor: Int64? = nil,
        riskAdjustmentMinor: Int64? = nil
    ) {
        self.availableCashMinor = availableCashMinor
        self.reliableExpectedIncomeMinor = reliableExpectedIncomeMinor
        self.expectedObligationsMinor = expectedObligationsMinor
        self.requiredGoalContributionMinor = requiredGoalContributionMinor
        self.minimumCashBufferMinor = minimumCashBufferMinor
        self.riskAdjustmentMinor = riskAdjustmentMinor
    }
}

public enum SafeToSpendEngine {
    public static func compute(_ input: SafeToSpendInput) -> SafeToSpendEstimate {
        // 全部非空计数
        let values = [
            input.availableCashMinor,
            input.reliableExpectedIncomeMinor,
            input.expectedObligationsMinor,
            input.requiredGoalContributionMinor,
            input.minimumCashBufferMinor,
            input.riskAdjustmentMinor,
        ]
        let present = values.compactMap { $0 }
        let cash = input.availableCashMinor // Available Cash 是必要条件
        guard let cash else { return .insufficientData }

        func safe(_ v: Int64?) -> Int64 { v ?? 0 }
        let raw = cash
            + safe(input.reliableExpectedIncomeMinor)
            - safe(input.expectedObligationsMinor)
            - safe(input.requiredGoalContributionMinor)
            - safe(input.minimumCashBufferMinor)
            - safe(input.riskAdjustmentMinor)

        if present.count == values.count { return .exact(raw) }
        // 缺 ≥1 项但现金已知 → 近似（缺省项按 0 处理并展示「约」）
        return .approximate(raw)
    }
}

// MARK: - Forecast（30/90 天支出预测，P10/P50/P90）

public struct ExpenseForecast: Hashable, Sendable {
    public let p10Minor: Int64
    public let p50Minor: Int64
    public let p90Minor: Int64
    public let currency: CurrencyCode
    public let days: Int
    public let basedOnDays: Int

    public init(p10Minor: Int64, p50Minor: Int64, p90Minor: Int64, currency: CurrencyCode, days: Int, basedOnDays: Int) {
        self.p10Minor = p10Minor
        self.p50Minor = p50Minor
        self.p90Minor = p90Minor
        self.currency = currency
        self.days = days
        self.basedOnDays = basedOnDays
    }
}

public enum ForecastEngine {
    /// 运行率预测：基于过去 `lookbackDays` 天的日均支出 × `days`，σ 用日支出标准差，
    /// P10/P50/P90 = p50 ∓ 1.28σ·days（正态近似，v0 启发式，参数属「不冻结」层）。
    /// 冷启动：首笔支出距今 <7 天 → nil（docs/05，不基于一两天的数据给预测）。
    public static func expenseForecast(
        transactions: [Transaction],
        reference: Date,
        lookbackDays: Int = 30,
        days: Int = 30,
        currency: CurrencyCode
    ) -> ExpenseForecast? {
        let interval = DateInterval(
            start: reference.addingTimeInterval(-Double(lookbackDays) * 86_400),
            end: reference
        )
        let windowExpenses = transactions.filter {
            $0.financialStatus == .active && $0.workflowStatus == .confirmed
                && $0.amount.currency == currency && $0.type == .expense
                && interval.contains($0.occurredAt)
        }
        // 冷启动守卫：首笔支出距今不足 7 天不出预测
        guard let first = windowExpenses.map(\.occurredAt).min(),
              reference.timeIntervalSince(first) >= 7 * 86_400 else { return nil }

        var daily: [Int64] = []
        for dayOffset in 0..<lookbackDays {
            let dayStart = interval.start.addingTimeInterval(Double(dayOffset) * 86_400)
            let dayInterval = DateInterval(start: dayStart, duration: 86_400)
            let total = windowExpenses.reduce(Int64(0)) { sum, t in
                containsHalfOpen(t.occurredAt, dayInterval) ? sum + t.amount.minorUnits : sum
            }
            daily.append(total)
        }
        let n = Double(daily.count)
        guard n >= 7 else { return nil }
        let mean = Double(daily.reduce(0, +)) / n
        let variance = daily.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / n
        let sigma = sqrt(variance)
        let p50 = mean * Double(days)
        let spread = 1.28 * sigma * Double(days)
        let p10 = max(0, (p50 - spread).rounded())
        let p90 = (p50 + spread).rounded()
        return ExpenseForecast(
            p10Minor: Int64(p10), p50Minor: Int64(p50.rounded()), p90Minor: Int64(p90),
            currency: currency, days: days, basedOnDays: lookbackDays
        )
    }
}

// MARK: - Goal（目标进度与偏离）

public struct GoalDefinition: Hashable, Codable, Sendable {
    public let id: GoalID
    public var name: String
    public var targetMinor: Int64
    public var currency: CurrencyCode
    public var deadline: Date?
    public var createdAt: Date

    public init(
        id: GoalID = GoalID(), name: String, targetMinor: Int64,
        currency: CurrencyCode, deadline: Date?, createdAt: Date
    ) {
        self.id = id
        self.name = name
        self.targetMinor = targetMinor
        self.currency = currency
        self.deadline = deadline
        self.createdAt = createdAt
    }
}

public enum GoalStatus: String, Sendable {
    case onTrack, atRisk, offTrack, achieved, insufficientData
}

public struct GoalProgress: Hashable, Sendable {
    public let goal: GoalDefinition
    public let savedMinor: Int64
    public let remainingMinor: Int64
    public let percent: Double
    public let requiredMonthlyMinor: Int64?
    public let projectedNetPaceMonthlyMinor: Int64?
    public let status: GoalStatus
}

public enum GoalEngine {
    /// v1 进度语义：目标创建以来的净现金流（收入−支出，转账中性）即「存下了多少」。
    public static func progress(
        goal: GoalDefinition,
        transactions: [Transaction],
        reference: Date
    ) -> GoalProgress {
        let interval = DateInterval(start: goal.createdAt, end: reference)
        let flow = CashflowEngine.cashflow(transactions: transactions, period: interval, currency: goal.currency)
        let saved = max(0, flow.netMinor)
        let remaining = max(0, goal.targetMinor - saved)
        let percent = goal.targetMinor > 0 ? Double(saved) / Double(goal.targetMinor) * 100 : 0

        var requiredMonthly: Int64?
        var projected: Int64?
        var status: GoalStatus = .insufficientData

        let elapsedDays = max(1, interval.duration / 86_400)
        let netPace = Double(flow.netMinor) / Double(elapsedDays) * 30
        projected = Int64(netPace.rounded())

        if let deadline = goal.deadline {
            let monthsLeft = max(1.0 / 3.0, deadline.timeIntervalSince(reference) / (30.0 * 86_400))
            requiredMonthly = Int64((Double(remaining) / monthsLeft).rounded())
        }

        if saved >= goal.targetMinor {
            status = .achieved
        } else if elapsedDays < 7 {
            status = .insufficientData // 冷启动 <7 天不下结论
        } else if let deadline = goal.deadline {
            let monthsLeft = max(1.0 / 3.0, deadline.timeIntervalSince(reference) / (30.0 * 86_400))
            let need = Double(remaining) / monthsLeft
            if netPace >= need { status = .onTrack }
            else if netPace >= need * 0.8 { status = .atRisk }
            else { status = .offTrack }
        } else {
            status = .onTrack
        }

        return GoalProgress(
            goal: goal, savedMinor: saved, remainingMinor: remaining,
            percent: percent, requiredMonthlyMinor: requiredMonthly,
            projectedNetPaceMonthlyMinor: projected, status: status
        )
    }
}
