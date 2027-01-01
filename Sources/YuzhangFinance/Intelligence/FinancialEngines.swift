import Foundation
import CryptoKit
import YuzhangDomain
import YuzhangShared

// L2/L4 财务智能引擎（冻结原则：Deterministic Core —— 所有数字由引擎算出，
// LLM 只做解释；「一切正常」是合法答案；禁止假精确）。

/// 半开区间判定 [start, end)：闭区间会在日槽边界把同一笔交易计入两天（实测 p50 翻倍）。
func containsHalfOpen(_ date: Date, _ interval: DateInterval) -> Bool {
    date >= interval.start && date < interval.end
}

/// 「本月至今」区间。**必须只有这一处实现**。
///
/// 右端点刻意包含"此刻"这一刻：`DateInterval` 的上下界是半开区间，
/// 若用 `duration = now - monthStart`，"刚刚记的那笔"就落在界外，
/// 于是首页说"本月已支出 ¥169.10"、Ask 说"¥172.60"——同一件事两处各算一遍，
/// 迟早对不上（本项目已经栽过两次）。这里统一为 `+ 1` 秒的右端点。
/// 「还有几天」的统一口径：**向下取整**（floor）。
///
/// 为什么不能直接 `Int(delta / 86_400)`：那是**向零截断**，
/// 于是"已过期半天"会被算成 0 → 界面上写成「今天扣费」（其实是昨天就该扣了），
/// 而"还有 0.9 天"也是 0 → 同样写「今天」。floor 后：未来的零点几天 = 今天（保守），
/// 过去的任何时间 = 负数（调用方的 `>= 0` 守卫自然就把它排除了）。
public func dayGap(from reference: Date, to date: Date) -> Int {
    Int(floor(date.timeIntervalSince(reference) / 86_400))
}

public func currentMonthToDateInterval(reference: Date, calendar: Calendar) -> DateInterval {
    let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: reference)) ?? reference
    return DateInterval(start: monthStart, duration: max(0, reference.timeIntervalSince(monthStart)) + 1)
}

/// 「今年至今」区间：与本月同一条理由（右端点包含此刻）。
public func currentYearToDateInterval(reference: Date, calendar: Calendar) -> DateInterval {
    let yearStart = calendar.date(from: calendar.dateComponents([.year], from: reference)) ?? reference
    return DateInterval(start: yearStart, duration: max(0, reference.timeIntervalSince(yearStart)) + 1)
}

// MARK: - Cashflow

public struct CashflowSummary: Hashable, Sendable {
    public let incomeMinor: Int64
    /// 支出净额（已扣退款，且不为负）。
    public let expenseMinor: Int64
    public let netMinor: Int64
    public let currency: CurrencyCode
    /// 区间内退款总额（**不参与扣减**的原始事实，A-07/B-21）。
    /// 有了它，"当月退得比花得多"这种情形才可被展示层还原。
    public let refundMinor: Int64

    public init(incomeMinor: Int64, expenseMinor: Int64, currency: CurrencyCode, refundMinor: Int64 = 0) {
        self.incomeMinor = incomeMinor
        self.expenseMinor = expenseMinor
        self.netMinor = incomeMinor - expenseMinor
        self.currency = currency
        self.refundMinor = refundMinor
    }

    /// 退款是否超过了当期的原始支出（此时净支出被截为 0，需要另行说明）。
    public var refundExceedsRawExpense: Bool { refundMinor > expenseMinor }
}

// MARK: - 多币种统计折算（U3）

/// 一笔交易对「本位币统计」的贡献额（分）。
///
/// - 同币种 → 原额。
/// - 外币 + 写入时快照汇率（迁移 028）→ 用 `effectAmountMinor`（confirm 时算好的账户币效应金额）。
/// - 外币但无快照（旧库）→ nil（**排除**，不编数——Fail Closed）。
///
/// 所有统计引擎统一走这一个口径，不再各自写 `t.amount.currency == currency` 过滤。
public func settledMinor(for t: Transaction, base: CurrencyCode) -> Int64? {
    guard t.countsTowardTotals else { return nil }
    if t.amount.currency == base { return t.amount.minorUnits }
    // 外币：优先用写入时快照的效应金额（与账本效应完全一致，INV-01）；
    // 用户已校正（银行实际入账）→ 校正值优先（U5）；
    // 旧库无快照 → nil（排除），不猜汇率。
    guard t.effectCurrency == base, let effect = t.settledEffectMinor else { return nil }
    return effect
}

public enum CashflowEngine {
    /// 区间现金流：转账不计入收入/支出（Transfer Neutrality），只统计 active + confirmed。
    /// 外币交易按写入时快照汇率折算进本位币统计（U3）。
    public static func cashflow(
        transactions: [Transaction],
        period: DateInterval,
        currency: CurrencyCode
    ) -> CashflowSummary {
        var income: Int64 = 0
        var expense: Int64 = 0
        var refund: Int64 = 0
        for t in transactions where t.countsTowardTotals {
            guard containsHalfOpen(t.occurredAt, period), t.type != .transfer else { continue }
            guard let settled = settledMinor(for: t, base: currency) else { continue }
            switch t.type {
            case .income: income = SafeInt64.adding(income, settled)
            case .expense: expense = SafeInt64.adding(expense, settled)
            case .refund:
                // **退款单独计数**（A-07/B-21）：此前只做 `expense -= refund` 再 `max(0, …)`，
                // 于是"当月退得比花得多"时，净额信息被截断，展示层再也还原不出退了多少。
                refund = SafeInt64.adding(refund, settled)
            case .transfer: break
            case .adjustment: break // 余额校准改余额，不改现金流（对账不是收支）
            }
        }
        // 支出净额 = 原始支出 − 退款（下限 0）；退款原始金额单独保留，供展示层还原。
        let netExpense = max(0, SafeInt64.subtracting(expense, refund))
        return CashflowSummary(
            incomeMinor: max(0, income), expenseMinor: netExpense,
            currency: currency, refundMinor: refund
        )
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
        for t in transactions where t.countsTowardTotals {
            guard containsHalfOpen(t.occurredAt, period),
                  t.type == .expense || t.type == .refund else { continue }
            guard let settled = settledMinor(for: t, base: currency) else { continue }
            let signed = t.type == .refund ? -settled : settled
            let name = t.categoryID.flatMap { names[$0.rawValue] } ?? CategoryFallback.name
            let entry = buckets[name] ?? (0, 0)
            buckets[name] = (SafeInt64.adding(entry.total, signed), entry.count + 1)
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
        for t in transactions where t.countsTowardTotals {
            guard t.type == .expense else { continue }
            guard let settled = settledMinor(for: t, base: currency) else { continue }
            if containsHalfOpen(t.occurredAt, current) { currentTotal = SafeInt64.adding(currentTotal, settled) }
            if containsHalfOpen(t.occurredAt, baseline) { baselineTotal = SafeInt64.adding(baselineTotal, settled) }
        }
        guard baselineTotal > 0 else { return nil } // 数据不足 → 不下结论（D 级数据充分性）
        let scale = Double(baselineDays) / Double(currentDays)
        let normalized = SafeInt64.convertingSaturating((Double(currentTotal) * scale).rounded())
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
        var currentByCategory: [String: Int64] = [:]
        var baselineByCategory: [String: Int64] = [:]
        for t in transactions where t.countsTowardTotals {
            guard t.type == .expense else { continue }
            guard let settled = settledMinor(for: t, base: currency) else { continue }
            let name = t.categoryID.flatMap { names[$0.rawValue] } ?? CategoryFallback.name
            if containsHalfOpen(t.occurredAt, current) { currentByCategory[name] = SafeInt64.adding(currentByCategory[name] ?? 0, settled) }
            if containsHalfOpen(t.occurredAt, baseline) { baselineByCategory[name] = SafeInt64.adding(baselineByCategory[name] ?? 0, settled) }
        }

        // **基线要按同长度折算后再比**。
        // 本月永远是不完整的（今天 10/20 → 本月只有 20 天），而基线是过去 3 个完整月（约 92 天）。
        // 直接相减的话，每个分类的"增量"都是负数、全被过滤掉 → 归因永远为空，
        // 只能回答"属于正常波动"——而同一句 headline 却写着"按日均折算"，两处口径自相矛盾。
        // 这是"为什么花这么多"这个功能实际上一直没起作用的原因。
        let scale = baseline.duration > 0 ? current.duration / baseline.duration : 1
        var deltas: [String: Int64] = [:]
        for (name, amount) in currentByCategory {
            let baselineScaled = SafeInt64.convertingSaturating((Double(baselineByCategory[name] ?? 0) * scale).rounded())
            deltas[name] = amount - baselineScaled
        }
        // 只在基线里出现、本月没有再花的分类，也要算进"减少"（不进贡献榜，但保证口径完整）
        for (name, amount) in baselineByCategory where currentByCategory[name] == nil {
            deltas[name] = -SafeInt64.convertingSaturating((Double(amount) * scale).rounded())
        }
        let positive = deltas.filter { $0.value > 0 }
        let positiveTotal = SafeInt64.sum(positive.values)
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

/// 为什么输入里必须有完整性：审计 C-08/C-02 指出的问题不是"算错了"，而是
/// **"用不完整的数据算出了看起来确定的数字"**。
/// 类型直接复用 `FinancialSnapshot.Completeness`，全项目只有一套完整性词汇。
public struct SafeToSpendInput: Sendable {
    public var availableCashMinor: Int64?          // Available Cash（现金类账户余额，来自快照重放）
    public var reliableExpectedIncomeMinor: Int64? // Reliable Expected Income（未来 30 天）
    public var expectedObligationsMinor: Int64?    // Expected Obligations（未来 30 天固定支出）
    public var requiredGoalContributionMinor: Int64?
    public var minimumCashBufferMinor: Int64?      // Constitution（用户认定绝不可跌破）
    public var riskAdjustmentMinor: Int64?
    /// 未来 30 天固定支出**是否已知**。
    ///
    /// 审计 C-08：`expectedObligationsMinor == nil` 被当成 0 参与公式并降级为"约"——
    /// 于是**最该保守的用户**（还没录房租/还款/保险）反而拿到偏高的"可放心花"。
    /// 必须区分两件事：
    ///   · `known` + 金额 0 = 我们确实知道他没有固定支出（用了两个月且没有周期项）；
    ///   · `unknown` = 不知道（新用户/历史太短）→ **不许给数字**。
    public var obligationsAvailability: InputAvailability = .known

    public enum InputAvailability: String, Sendable, Hashable {
        case known
        case unknown
    }

    /// 是否含**估算项**（A-04）：未来义务用中位额、风险调整用日均外推、
    /// 预期收入用历史中位数——它们都只是估算。
    /// 修前只要六项非 nil 就给 `.exact`，等于把估算当确定事实发布。
    public var hasEstimatedInputs: Bool = false

    /// 余额与历史的完整程度。默认 `.complete` 只为兼容既有的字段级测试；
    /// **生产路径必须由 `SafeToSpendInputBuilder` 按 `FinancialSnapshot` 填写**。
    public var balanceCompleteness: FinancialSnapshot.Completeness = .complete

    public init(
        availableCashMinor: Int64? = nil,
        reliableExpectedIncomeMinor: Int64? = nil,
        expectedObligationsMinor: Int64? = nil,
        requiredGoalContributionMinor: Int64? = nil,
        minimumCashBufferMinor: Int64? = nil,
        riskAdjustmentMinor: Int64? = nil,
        balanceCompleteness: FinancialSnapshot.Completeness = .complete,
        obligationsAvailability: InputAvailability = .known,
        hasEstimatedInputs: Bool = false
    ) {
        self.availableCashMinor = availableCashMinor
        self.reliableExpectedIncomeMinor = reliableExpectedIncomeMinor
        self.expectedObligationsMinor = expectedObligationsMinor
        self.requiredGoalContributionMinor = requiredGoalContributionMinor
        self.minimumCashBufferMinor = minimumCashBufferMinor
        self.riskAdjustmentMinor = riskAdjustmentMinor
        self.balanceCompleteness = balanceCompleteness
        self.obligationsAvailability = obligationsAvailability
        self.hasEstimatedInputs = hasEstimatedInputs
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

        // **发布门（P0-4）**：结论等级由统一门控决定，不在这里各自判断。
        let verdict = FinancialConclusionGate.verdict(for: input.balanceCompleteness)
        guard verdict.allowsAnyConclusion else { return .insufficientData }

        // **义务未知就不给数字**（C-08）：把"不知道"当成"没有"会把额度算高，
        // 而这类用户恰恰最需要保守估计。
        guard input.obligationsAvailability == .known else { return .insufficientData }

        // 溢出安全：任何一步溢出都不能返回一个"看起来正常"的数（审计 P0-5）。
        var raw = cash
        let terms: [(Int64?, Int64)] = [
            (input.reliableExpectedIncomeMinor, 1),
            (input.expectedObligationsMinor, -1),
            (input.requiredGoalContributionMinor, -1),
            (input.minimumCashBufferMinor, -1),
            (input.riskAdjustmentMinor, -1),
        ]
        for (value, sign) in terms {
            guard let value else { continue }
            let scaled = value.multipliedReportingOverflow(by: sign)
            guard !scaled.overflow else { return .insufficientData }
            let next = raw.addingReportingOverflow(scaled.partialValue)
            guard !next.overflow else { return .insufficientData }
            raw = next.partialValue
        }

        // 暂定结论只能给"约"；确定性结论才允许 exact。
        if !verdict.allowsAssertiveNumbers { return .approximate(raw) }
        // **含估算项就不能标"确定"**（A-04）：义务/收入/风险都是历史外推。
        if present.count == values.count, !input.hasEstimatedInputs { return .exact(raw) }
        // 缺 ≥1 项但现金已知 → 近似（缺省项按 0 处理并展示「约」）
        return .approximate(raw)
    }

    // MARK: - 解释（结果被截断为 0 时必须说明"是什么吃掉了额度"）

    public struct Explanation: Hashable, Sendable {
        /// 原始结果为负（被下限截断为 0）。
        public let isClamped: Bool
        public let rawMinor: Int64
        /// 各项扣减（金额降序，不含 0）——用于向用户解释"钱去哪了"。
        public let deductions: [(label: String, minor: Int64)]
        public var largest: (label: String, minor: Int64)? { deductions.first }

        public init(isClamped: Bool, rawMinor: Int64, deductions: [(label: String, minor: Int64)]) {
            self.isClamped = isClamped
            self.rawMinor = rawMinor
            self.deductions = deductions
        }

        public static func == (lhs: Explanation, rhs: Explanation) -> Bool {
            lhs.isClamped == rhs.isClamped && lhs.rawMinor == rhs.rawMinor
                && lhs.deductions.map(\.label) == rhs.deductions.map(\.label)
                && lhs.deductions.map(\.minor) == rhs.deductions.map(\.minor)
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(isClamped); hasher.combine(rawMinor)
            hasher.combine(deductions.map(\.label)); hasher.combine(deductions.map(\.minor))
        }
    }

    /// 为什么是这个数：列出扣减项。结果 ≤0 时**必须**给用户一个说法，
    /// 否则「净值 2.4 万却显示可放心使用 ¥0」看起来就是坏了。
    public static func explain(_ input: SafeToSpendInput) -> Explanation {
        func safe(_ v: Int64?) -> Int64 { v ?? 0 }
        let cash = safe(input.availableCashMinor)
        let raw = cash
            + safe(input.reliableExpectedIncomeMinor)
            - safe(input.expectedObligationsMinor)
            - safe(input.requiredGoalContributionMinor)
            - safe(input.minimumCashBufferMinor)
            - safe(input.riskAdjustmentMinor)
        var deductions: [(label: String, minor: Int64)] = []
        if let v = input.requiredGoalContributionMinor, v > 0 { deductions.append(("目标月供", v)) }
        if let v = input.minimumCashBufferMinor, v > 0 { deductions.append(("现金底线", v)) }
        if let v = input.riskAdjustmentMinor, v > 0 { deductions.append(("本月剩余日常支出", v)) }
        if let v = input.expectedObligationsMinor, v > 0 { deductions.append(("未来 30 天固定扣费", v)) }
        deductions.sort { $0.minor > $1.minor }
        return Explanation(isClamped: raw <= 0, rawMinor: raw, deductions: deductions)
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
    // 可重放（INV-17）：同输入 + 同 seed = 同分位。seed 由输入快照派生 →
    // 同一账本状态重复预测结果稳定（不抖动），审计可复现。
    public let seed: UInt64
    public let modelVersion: String
    /// 输入快照哈希（lookback 天数/日均/σ/窗口），证明"当时看到的是这一版输入"。
    public let inputSnapshot: String
    public let simulations: Int

    public init(
        p10Minor: Int64, p50Minor: Int64, p90Minor: Int64, currency: CurrencyCode,
        days: Int, basedOnDays: Int, seed: UInt64 = 0, modelVersion: String = "montecarlo-v1",
        inputSnapshot: String = "", simulations: Int = 0
    ) {
        self.p10Minor = p10Minor
        self.p50Minor = p50Minor
        self.p90Minor = p90Minor
        self.currency = currency
        self.days = days
        self.basedOnDays = basedOnDays
        self.seed = seed
        self.modelVersion = modelVersion
        self.inputSnapshot = inputSnapshot
        self.simulations = simulations
    }
}

/// 可重放伪随机数（SplitMix64）：避免引入外部依赖，同 seed 序列完全确定。
struct SplitMix64: RandomNumberGenerator {
    var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// [0,1) 均匀分布（53 位精度）。
    mutating func uniform01() -> Double {
        Double(next() >> 11) * (1.0 / 9_007_199_254_740_992.0)
    }
}

public enum ForecastEngine {
    /// 某时刻所在"自然日"的起点。预测按天分桶，必须与用户所在时区一致。
    static func calendarDayStart(_ date: Date, timeZone: TimeZone = .current) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        return calendar.startOfDay(for: date)
    }

    public static let modelVersion = "montecarlo-v1"
    public static let simulationCount = 10_000

    /// 蒙特卡洛支出预测（规格 §六：10,000 次模拟 → P10/P50/P90，必须可重放）。
    /// 每日支出 ~ Normal(日均, σ)（截断到 ≥0），模拟 `days` 天求总额分布。
    /// 冷启动：首笔支出距今 <7 天 → nil（docs/05，不基于一两天的数据给预测）。
    public static func expenseForecast(
        transactions: [Transaction],
        reference: Date,
        lookbackDays: Int = 30,
        days: Int = 30,
        currency: CurrencyCode,
        seed: UInt64? = nil,
        simulations: Int = simulationCount
    ) -> ExpenseForecast? {
        let interval = DateInterval(
            start: reference.addingTimeInterval(-Double(lookbackDays) * 86_400),
            end: reference
        )
        // 退款要参与（支出口径 = 支出 − 退款，与首页/账本页/趋势图一致）；
        // 只收 `.expense` 会让"退了一笔"完全不影响预测。
        // 外币按写入时快照汇率折算（与回测的实际值同一口径，此前预测只认同币种、回测却算折算）。
        let windowExpenses = transactions.filter {
            $0.countsTowardTotals
                && ($0.type == .expense || $0.type == .refund)
                && interval.contains($0.occurredAt)
                && settledMinor(for: $0, base: currency) != nil
        }
        // 冷启动守卫：首笔支出距今不足 7 天不出预测
        guard let first = windowExpenses.map(\.occurredAt).min(),
              reference.timeIntervalSince(first) >= 7 * 86_400 else { return nil }

        // **只按"确实记过账的那些天"算日均**：窗口里"还没开始记账的日子"不是零消费，
        // 拿它们去摊会把新用户的预测系统性压低（只记 10 天账 → 摊到 30 天上，低 3 倍）。
        // **只算完整的天**：参考时刻所在的"今天"才过了一半，把它当一个整天会白摊一个零，
        // 每次预测都被系统性压低约 1/观察天数（30 天窗口 ≈ −3%）。
        let firstDayStart = calendarDayStart(first)
        let completeDays = min(lookbackDays, max(1, Int(reference.timeIntervalSince(firstDayStart) / 86_400)))
        let observedDays = completeDays
        let todayStart = calendarDayStart(reference)

        var daily: [Int64] = []
        for dayOffset in 0..<observedDays {
            let dayStart = todayStart.addingTimeInterval(-Double(observedDays - dayOffset) * 86_400)
            let dayInterval = DateInterval(start: dayStart, duration: 86_400)
            let total = windowExpenses.reduce(Int64(0)) { sum, t in
                guard containsHalfOpen(t.occurredAt, dayInterval),
                      let settled = settledMinor(for: t, base: currency) else { return sum }
                // 单日净值截断到 ≥0：模拟的是"每天花多少"，负数没有意义
                return SafeInt64.adding(sum, t.type == .refund ? -settled : settled)
            }
            daily.append(max(0, total))
        }
        let n = Double(daily.count)
        guard n >= 7 else { return nil }
        let mean = Double(daily.reduce(0, +)) / n
        let variance = daily.reduce(0.0) { $0 + pow(Double($1) - mean, 2) } / n
        let sigma = sqrt(variance)

        // 输入快照 + 派生 seed：同账本状态 → 同预测（不抖动）；审计可复现（INV-17）
        let snapshotPayload = "v1|\(modelVersion)|\(lookbackDays)|\(days)|\(Int(n))|\(mean)|\(sigma)"
        let digest = SHA256.hash(data: Data(snapshotPayload.utf8))
        let snapshotHash = digest.map { String(format: "%02x", $0) }.joined()
        let resolvedSeed = seed ?? UInt64(snapshotHash.prefix(16), radix: 16) ?? 0x5EED_2026_1010

        var totals = [Double](repeating: 0, count: simulations)
        var rng = SplitMix64(seed: resolvedSeed)
        let twoPi = 2.0 * Double.pi
        for index in 0..<simulations {
            var total = 0.0
            for _ in 0..<days {
                // Box-Muller：两路均匀分布 → 正态采样；截断到 ≥0（单日支出不为负）
                let u1 = max(rng.uniform01(), 1e-12)
                let u2 = rng.uniform01()
                let sample = mean + sigma * sqrt(-2 * log(u1)) * cos(twoPi * u2)
                total += max(0, sample)
            }
            totals[index] = total
        }
        totals.sort()
        func percentile(_ p: Double) -> Int64 {
            let idx = min(max(Int((p / 100.0 * Double(simulations - 1)).rounded()), 0), max(0, totals.count - 1))
            return SafeInt64.convertingSaturating(totals[idx].rounded())
        }

        return ExpenseForecast(
            p10Minor: percentile(10), p50Minor: percentile(50), p90Minor: percentile(90),
            // basedOnDays 报**真实观察天数**（不是回看窗口长度）：用户据此判断这个预测有多可靠
            currency: currency, days: days, basedOnDays: Int(n),
            seed: resolvedSeed, modelVersion: modelVersion,
            inputSnapshot: snapshotHash, simulations: simulations
        )
    }

    // MARK: - 回测（规格 §六：MAE / MAPE / Bias / Coverage）

    /// 一个窗口的**实际净支出**：与预测同一口径——外币按快照汇率折算、退款抵支出、单日下限 0。
    /// 预测"每天花多少"不能为负，所以实际值也按日截断（否则两边比的不是同一件事）。
    public static func actualNetExpense(
        transactions: [Transaction], currency: CurrencyCode, period: DateInterval
    ) -> Int64 {
        var byDay: [Date: Int64] = [:]
        for t in transactions where t.countsTowardTotals {
            guard containsHalfOpen(t.occurredAt, period),
                  t.type == .expense || t.type == .refund,
                  let settled = settledMinor(for: t, base: currency) else { continue }
            let day = calendarDayStart(t.occurredAt)
            let delta = t.type == .refund ? -settled : settled
            byDay[day, default: 0] = SafeInt64.adding(byDay[day] ?? 0, delta)
        }
        return byDay.values.reduce(Int64(0)) { SafeInt64.adding($0, max(0, $1)) }
    }

    public struct ForecastBacktest: Hashable, Sendable {
        public let windows: Int
        /// 平均绝对误差（minor units）。
        public let maeMinor: Double
        /// 平均绝对百分比误差（%）。
        public let mapePercent: Double
        /// 系统性偏差（%）：正 = 系统性高估，负 = 低估。
        public let biasPercent: Double
        /// 实际值落入 P10–P90 区间的比例（%）。
        public let coveragePercent: Double
    }

    /// 沿时间轴向回走 `windows` 个窗口：在每个历史点上用当时可得的数据做预测，
    /// 与随后 `windowDays` 天的实际支出对比。预测点冷启动则跳过该窗口。
    public static func backtest(
        transactions: [Transaction],
        reference: Date,
        currency: CurrencyCode,
        windows: Int = 6,
        windowDays: Int = 30,
        lookbackDays: Int = 30
    ) -> ForecastBacktest? {
        var errors: [Double] = []
        var percentErrors: [Double] = []
        var biases: [Double] = []
        var covered = 0
        var evaluated = 0

        for index in 0..<max(1, windows) {
            let forecastAt = reference.addingTimeInterval(Double(-index * windowDays) * 86_400)
            let actualStart = forecastAt
            let actualEnd = forecastAt.addingTimeInterval(Double(windowDays) * 86_400)
            guard actualEnd <= reference else { continue }   // 实际窗口必须完整落在过去
            guard let forecast = expenseForecast(
                transactions: transactions, reference: forecastAt,
                lookbackDays: lookbackDays, days: windowDays, currency: currency,
                simulations: 2_000
            ) else { continue }

            let actualInterval = DateInterval(start: actualStart, duration: actualEnd.timeIntervalSince(actualStart))
            let actual = actualNetExpense(transactions: transactions, currency: currency, period: actualInterval)
            guard actual > 0 else { continue }

            let error = Double(forecast.p50Minor - actual)
            errors.append(abs(error))
            percentErrors.append(abs(error) / Double(actual) * 100)
            biases.append(error / Double(actual) * 100)
            if Double(actual) >= Double(forecast.p10Minor) && Double(actual) <= Double(forecast.p90Minor) {
                covered += 1
            }
            evaluated += 1
        }
        guard evaluated > 0 else { return nil }
        let count = Double(evaluated)
        return ForecastBacktest(
            windows: evaluated,
            maeMinor: errors.reduce(0, +) / count,
            mapePercent: percentErrors.reduce(0, +) / count,
            biasPercent: biases.reduce(0, +) / count,
            coveragePercent: Double(covered) / count * 100
        )
    }
}

// MARK: - Goal（目标进度与偏离）

public struct GoalProgress: Hashable, Sendable {
    public let goal: GoalDefinition
    public let savedMinor: Int64
    public let remainingMinor: Int64
    public let percent: Double
    public let requiredMonthlyMinor: Int64?
    public let projectedNetPaceMonthlyMinor: Int64?
    public let status: GoalPaceStatus
}

public enum GoalEngine {
    /// v1 进度语义：目标创建以来的净现金流（收入−支出，转账中性）即「存下了多少」。
    public static func progress(
        goal: GoalDefinition,
        transactions: [Transaction],
        reference: Date
    ) -> GoalProgress {
        // 时钟回拨/未来创建时间防护（TDD 战役三 R10：DateInterval(start:end:) 在 end<start 时 trap）
        let effectiveEnd = max(goal.createdAt, reference)
        let interval = DateInterval(start: goal.createdAt, end: effectiveEnd)
        let flow = CashflowEngine.cashflow(transactions: transactions, period: interval, currency: goal.currency)
        let saved = max(0, flow.netMinor)
        let remaining = max(0, goal.targetMinor - saved)
        // 进度封顶 100%：超额的部分（存了 ¥2,000 / 目标 ¥1,000）会让百分比变成 200%，
        // 界面上就是"进度条溢出的 200%"。真实金额在 savedMinor 里，不必靠百分比表达超额。
        let percent = goal.targetMinor > 0
            ? min(100, Double(saved) / Double(goal.targetMinor) * 100)
            : 0

        var requiredMonthly: Int64?
        var projected: Int64?
        var status: GoalPaceStatus = .insufficientData

        let elapsedDays = max(1, interval.duration / 86_400)
        let netPace = Double(flow.netMinor) / Double(elapsedDays) * 30

        // 观察不足 7 天就不给"月化"结论：把 1 天的净流乘 30 会得到荒唐的月节奏
        // （与"日均消费"那次同源：窗口不足就别外推）。
        if elapsedDays >= 7 {
            projected = SafeInt64.converting(netPace.rounded())
        } else {
            projected = nil
        }

        // 截止日已过：不再回答"每月需存多少"（剩余 ÷ 1/3 个月 = 3 倍剩余，是荒唐数）
        let deadlinePassed = goal.deadline.map { $0 < reference } ?? false
        if let deadline = goal.deadline, !deadlinePassed {
            let monthsLeft = max(1.0 / 3.0, deadline.timeIntervalSince(reference) / (30.0 * 86_400))
            requiredMonthly = SafeInt64.convertingSaturating((Double(remaining) / monthsLeft).rounded())
        }

        if saved >= goal.targetMinor {
            status = .achieved
        } else if deadlinePassed {
            status = .overdue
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

// MARK: - Safe-to-Spend 输入装配（唯一口径）

/// 把 6 项输入从账本推导出来。**这是全项目唯一允许装配 Safe-to-Spend 输入的地方**：
/// 首页卡片、Siri 快捷指令、Agent 工具都必须经由此处，否则口径必然分叉
/// （规格：禁止任何模块重造 Safe-to-Spend 公式）。
public enum SafeToSpendInputBuilder {
    /// **已验证账本视图**入口（发布路径首选）：账户/交易/事件/版本同源且完整性干净。
    ///
    /// 与下面 `build(transactions:…)` 的关系：那个版本是"纯计算入口"（测试与离线分析用），
    /// 它无法在类型上保证数据干净；生产路径应走这个。
    public static func build(
        view: VerifiedLedgerView,
        recurring: [RecurringSeries],
        incomeModel: IncomeModel?,
        goals: [GoalDefinition],
        bufferMinor: Int64?,
        reference: Date,
        currency: CurrencyCode,
        calendar: Calendar = .current,
        snapshot: FinancialSnapshot? = nil
    ) -> SafeToSpendInput {
        build(
            transactions: view.transactions, accounts: view.accounts,
            categories: view.categories, recurring: recurring,
            incomeModel: incomeModel, goals: goals, bufferMinor: bufferMinor,
            reference: reference, currency: currency, calendar: calendar,
            snapshot: snapshot
        )
    }

    public static func build(
        transactions: [Transaction],
        accounts: [Account],
        categories: [CategoryRecord],
        recurring: [RecurringSeries],
        incomeModel: IncomeModel?,
        goals: [GoalDefinition],
        bufferMinor: Int64?,
        reference: Date,
        currency: CurrencyCode,
        calendar: Calendar = .current,
        snapshot: FinancialSnapshot? = nil
    ) -> SafeToSpendInput {
        // B-14 在本轮被"节奏统一"彻底消除：首页的日常支出不再走"本月区间"，
        // 而是与购买决策共用 `SpendingPace`（最近 30 天固定窗口）。
        // 于是"装配器少 +1 秒导致漏掉此刻这笔"的分叉不再存在。

        // **可用现金只有一个来源：账本重放快照**。
        // 修前这里是 `现金类账户期初余额之和 + 本月净流`——跨月后系统性偏
        // （上月结转被丢掉），校准 adjustment 也不进这个口径（越校准越偏）。
        // 没有快照时不自己算一套，而是把完整性标成 `.unknown`，
        // 由 `SafeToSpendEngine.compute` 拒绝给出数字。
        let availableCash: Int64? = snapshot?.cashTotalMinor
        let completeness: FinancialSnapshot.Completeness = snapshot?.completeness ?? .unknown

        // 可靠预期收入：30 天内到期且非"不规律"
        let expectedIncome: Int64? = {
            guard let incomeModel, incomeModel.reliability != .irregular else { return nil }
            let days = incomeModel.nextExpectedAt.timeIntervalSince(reference) / 86_400
            return (days >= -7 && days <= 30) ? incomeModel.medianAmountMinor : nil
        }()

        // 未来 30 天周期义务（含一个周期内的第二次扣费）
        var obligations: Int64 = 0
        var obligationCount = 0
        for series in recurring where series.currency == currency {
            let days = series.nextExpectedAt.timeIntervalSince(reference) / 86_400
            // **已逾期（days < 0）不计入"未来 30 天"**（B-15/A-05）：
            // 它已经到期了，放进来等于把同一笔钱重复计成"未来支出"；
            // 逾期本身应该另行提示，而不是混进预算扣减。
            guard days >= 0, days <= 30 else { continue }
            obligations = SafeInt64.adding(obligations, series.medianAmountMinor)
            obligationCount += 1
            if days + Double(series.intervalDays) <= 30 { obligations += series.medianAmountMinor }
        }

        // **义务"未知"不等于"没有"**（C-08）：
        // 用户用了 ≥30 天且没识别到周期项 → 我们认为他确实没有固定支出（记 0，可给确定结论）；
        // 否则（新用户/历史太短）→ unknown，引擎拒绝给数字，而不是拿 0 算一个偏高的"可放心花"。
        //
        // 门槛曾是 60 天——后果是**头两个月首页旗舰数字永远是"暂无法可靠估算"**（用户实测：
        // "一直是暂无法可靠估算，明明已经有很多记账数据"）。30 天的取舍：
        // 周缴/双周缴（≥3 次样本）此时已被 RecurringEngine 识别；月缴要 ~60 天才够 3 次，
        // 但一个月历史里毫无周期痕迹时，"大概没有大额固定支出"是合理 stance——
        // 且结果仍会因收入/风险等估算项被标成「约」（A-04），不会冒充确定值。
        let historyDays: Double = {
            guard let earliest = transactions.map(\.occurredAt).min() else { return 0 }
            return max(0, reference.timeIntervalSince(earliest) / 86_400)
        }()
        // 只要**存在**该币种的周期项，义务就是"已知"的——即使这次窗口内一条都不在
        // （例如全部已逾期），那也是"未来 30 天没有固定扣费"这个确定事实，而不是"不知道"。
        let hasRecurringSeries = recurring.contains { $0.currency == currency }
        let obligationsAvailability: SafeToSpendInput.InputAvailability =
            (hasRecurringSeries || historyDays >= 30) ? .known : .unknown
        // 已知为零时用 0 而不是 nil：nil 会走"缺项按 0 + 约"，等于把两件事混成一件。
        let expectedObligations: Int64? = obligationsAvailability == .known ? obligations : nil

        let goalMonthly = goals.compactMap {
            GoalEngine.progress(goal: $0, transactions: transactions, reference: reference).requiredMonthlyMinor
        }.reduce(Int64(0), +)

        // 风险调整：本月剩余天的日常消费。**节奏来源统一**（B-16）：
        // 用 `SpendingPace`（最近 30 天固定窗口），不再用"本月至今/已过天数"——
        // 后者在月初会把一天的消费外推成整月。
        let risk: Int64? = SpendingPace.restOfMonthRisk(
            transactions: transactions, reference: reference, currency: currency, calendar: calendar
        )

        return SafeToSpendInput(
            availableCashMinor: availableCash,
            reliableExpectedIncomeMinor: expectedIncome,
            expectedObligationsMinor: expectedObligations,
            requiredGoalContributionMinor: goalMonthly > 0 ? goalMonthly : nil,
            minimumCashBufferMinor: bufferMinor,
            riskAdjustmentMinor: risk,
            balanceCompleteness: completeness,
            obligationsAvailability: obligationsAvailability,
            // 这三项都是估算：预期收入=历史中位数、义务=周期中位额、风险=日均外推
            hasEstimatedInputs: expectedIncome != nil || obligations > 0 || risk != nil
        )
    }
}
