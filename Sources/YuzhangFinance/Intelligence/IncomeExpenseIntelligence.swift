import Foundation
import YuzhangDomain
import YuzhangShared

// 审计 P1-1「Financial State 统一快照与增量」、P1-3「Income Intelligence」、P1-4「Expense Intelligence」。
//
// 此前各引擎各自从原始交易里捞数据：收入模型只认"≥3 笔、20–35 天"的工资节奏（认不出就什么都不说）；
// 支出侧没有"结构"——固定承诺 vs 可变支出混在一起，周咖啡和房贷是同一个"月均"。
// 本文件三件事：
//   1. LedgerAggregates —— 账本的派生聚合（唯一入口、带版本），**增量追加 ≡ 全量重算**（性质测试锁死）；
//   2. IncomeIntelligence / ExpenseIntelligence —— 从聚合得出收入来源/规律/变化 与 消费结构/周期/异常；
//   3. LedgerIntelligenceSnapshot —— 把收入、支出、承诺、现金流情景、风险、多目标绑成**一份**快照，
//      带 ledgerVersion / 完整性 / 模型版本，财务页只读这一份（不再每张卡各算一遍、各算各的）。
// 纪律：数字全部确定性；样本不够就说"还看不出来"，不给假精确；每条结论附人话证据。

// MARK: - 1. 账本聚合（增量 ≡ 全量）

/// 统计口径的聚合层：只收 `countsTowardTotals` 且能折算到本位币的交易；折不了的外币**计数并排除**
/// （不猜汇率），调用方据此如实说明"N 笔外币没算进来"。
public struct LedgerAggregates: Hashable, Sendable {
    public let currency: CurrencyCode
    public let calendar: Calendar
    /// 按日期升序（同日按 id 稳定排序）。
    public let incomes: [Transaction]
    /// 支出与退款（退款在聚合时抵减）。
    public let expenses: [Transaction]
    public let firstTransactionAt: Date?
    public let lastTransactionAt: Date?
    /// 参与统计的交易数（含转账/调整——它们是账本的一部分，只是不进收支）。
    public let transactionCount: Int
    /// 因无法折算到本位币而被排除的交易数（旧库外币行、无快照汇率）。
    public let excludedCount: Int

    public init(transactions: [Transaction], currency: CurrencyCode, calendar: Calendar) {
        self.currency = currency
        self.calendar = calendar
        var incomes: [Transaction] = []
        var expenses: [Transaction] = []
        var first: Date?
        var last: Date?
        var count = 0
        var excluded = 0
        for t in transactions where t.countsTowardTotals {
            count += 1
            first = first.map { min($0, t.occurredAt) } ?? t.occurredAt
            last = last.map { max($0, t.occurredAt) } ?? t.occurredAt
            guard settledMinor(for: t, base: currency) != nil else { excluded += 1; continue }
            switch t.type {
            case .income: incomes.append(t)
            case .expense, .refund: expenses.append(t)
            case .transfer, .adjustment: break
            }
        }
        self.incomes = Self.sorted(incomes)
        self.expenses = Self.sorted(expenses)
        self.firstTransactionAt = first
        self.lastTransactionAt = last
        self.transactionCount = count
        self.excludedCount = excluded
    }

    private init(
        currency: CurrencyCode, calendar: Calendar, incomes: [Transaction], expenses: [Transaction],
        first: Date?, last: Date?, count: Int, excluded: Int
    ) {
        self.currency = currency
        self.calendar = calendar
        self.incomes = incomes
        self.expenses = expenses
        self.firstTransactionAt = first
        self.lastTransactionAt = last
        self.transactionCount = count
        self.excludedCount = excluded
    }

    private static func sorted(_ txs: [Transaction]) -> [Transaction] {
        txs.sorted { ($0.occurredAt, $0.id.rawValue.uuidString) < ($1.occurredAt, $1.id.rawValue.uuidString) }
    }

    /// **增量追加**：只处理新交易，不重扫旧的。纯追加语义——任何更正/删除/冲销都必须全量重建
    /// （账本版本会变，调用方按版本判断该走哪条路）。性质：`全量(旧+新) == 增量(全量(旧), 新)`。
    public func appending(_ new: [Transaction]) -> LedgerAggregates {
        guard !new.isEmpty else { return self }
        let merged = LedgerAggregates(transactions: new, currency: currency, calendar: calendar)
        return LedgerAggregates(
            currency: currency, calendar: calendar,
            incomes: Self.sorted(incomes + merged.incomes),
            expenses: Self.sorted(expenses + merged.expenses),
            first: [firstTransactionAt, merged.firstTransactionAt].compactMap { $0 }.min(),
            last: [lastTransactionAt, merged.lastTransactionAt].compactMap { $0 }.max(),
            count: transactionCount + merged.transactionCount,
            excluded: excludedCount + merged.excludedCount
        )
    }

    public var isEmpty: Bool { transactionCount == 0 }

    /// 观察窗口（月）：从首笔交易到参考日。不足 28 天视为"还没观察满一个月"。
    public func observedMonths(reference: Date) -> Double? {
        guard let first = firstTransactionAt else { return nil }
        let start = calendar.startOfDay(for: first)
        let days = reference.timeIntervalSince(start) / 86_400
        guard days >= 28 else { return nil }
        return days / 30.4375
    }
}

// MARK: - 2. 收入智能

public struct IncomeSource: Hashable, Sendable {
    public let label: String
    public let totalMinor: Int64
    public let count: Int
    /// 占总收入比例（0…1）。
    public let share: Double
    public let medianAmountMinor: Int64
    /// 本来源自己的到账规律（不足 3 笔 → nil）。
    public let regularity: IncomeIntelligence.Regularity?
}

public struct IncomeIntelligence: Hashable, Sendable {
    public enum Regularity: String, Hashable, Sendable {
        case regular        // 间隔稳、金额稳
        case semiRegular    // 一边稳
        case irregular
        case insufficientData

        public var title: String {
            switch self {
            case .regular: return "规律"
            case .semiRegular: return "较规律"
            case .irregular: return "不规律"
            case .insufficientData: return "样本不足"
            }
        }
    }

    public let currency: CurrencyCode
    public let occurrences: Int
    public let totalMinor: Int64
    /// 按观察月数归一化的月均收入；观察不足一个月 → nil（不给假精确）。
    public let monthlyAverageMinor: Int64?
    public let observedMonths: Double?
    public let sources: [IncomeSource]
    /// 整条收入流的规律（现金流规划用的是它：钱什么时候会来）。
    public let regularity: Regularity
    public let medianIntervalDays: Int?
    public let amountCoefficientOfVariation: Double?
    /// 最近 3 笔均值相对之前 3 笔均值的变化（%）；不足 6 笔 → nil。
    public let trendPercent: Double?
    public let nextExpectedAt: Date?
    public let expectedRangeMinor: ClosedRange<Int64>?
    public let evidence: [String]

    public var isInsufficient: Bool { regularity == .insufficientData }
}

public enum IncomeIntelligenceEngine {
    public static func analyze(
        aggregates: LedgerAggregates, categories: [CategoryRecord], reference: Date
    ) -> IncomeIntelligence {
        let incomes = aggregates.incomes.filter { $0.occurredAt <= reference }
        let currency = aggregates.currency
        let observedMonths = aggregates.observedMonths(reference: reference)
        let names = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        func label(_ t: Transaction) -> String { t.categoryID.flatMap { names[$0] } ?? "未分类" }
        func minor(_ t: Transaction) -> Int64 { settledMinor(for: t, base: currency) ?? 0 }

        var total: Int64 = 0
        for t in incomes { total = SafeInt64.adding(total, minor(t)) }
        // 不足 3 笔不给月均：2 笔收入的"月均"没有意义（禁假精确）
        let monthlyAverage = incomes.count >= 3
            ? observedMonths.map { SafeInt64.convertingSaturating((Double(total) / $0).rounded()) }
            : nil

        // 来源
        let grouped = Dictionary(grouping: incomes) { label($0) }
        let sources: [IncomeSource] = grouped.map { name, txs in
            let amounts = txs.map(minor).sorted()
            let sum = amounts.reduce(Int64(0), SafeInt64.adding)
            return IncomeSource(
                label: name, totalMinor: sum, count: amounts.count,
                share: total > 0 ? Double(sum) / Double(total) : 0,
                medianAmountMinor: RecurringEngine.median(amounts),
                regularity: Self.regularity(of: txs.map { ($0.occurredAt, minor($0)) }).regularity
            )
        }.sorted { $0.totalMinor > $1.totalMinor || ($0.totalMinor == $1.totalMinor && $0.label < $1.label) }

        let judged = Self.regularity(of: incomes.map { ($0.occurredAt, minor($0)) })
        let regularity = judged.regularity
        let amountCV = judged.amountCV
        let medianInterval = judged.medianIntervalDays
        let trend = trend(incomes.map(minor))

        // 下次到账与区间：只有规律收入才给（不规律的收入不给日期——那是编的）
        var next: Date?
        var range: ClosedRange<Int64>?
        if regularity == .regular || regularity == .semiRegular, let interval = medianInterval, let last = incomes.last {
            next = last.occurredAt.addingTimeInterval(Double(interval) * 86_400)
            let amounts = incomes.map(minor)
            let medianAmount = RecurringEngine.median(amounts)
            let cv = amountCV ?? 0
            range = (max(0, Int64((Double(medianAmount) * (1 - min(1, cv))).rounded())))
                ... Int64((Double(medianAmount) * (1 + min(1, cv))).rounded())
        }

        // 人话证据
        var evidence: [String] = []
        if incomes.count < 3 {
            evidence.append(incomes.isEmpty ? "还没有收入记录，谈不上规律" : "只有 \(incomes.count) 笔收入记录，还看不出规律")
        } else {
            let top = sources.first.map { "\($0.label)（\(percent($0.share))）" } ?? ""
            evidence.append("收入 \(incomes.count) 笔，来自 \(sources.count) 个来源；主要来源：\(top)")
            if let interval = medianInterval {
                evidence.append("到账间隔中位 \(interval) 天，金额\(amountCV == nil || amountCV! < 0.15 ? "稳定" : "有波动")——\(regularity.title)")
            }
        }
        if let monthlyAverage {
            evidence.append("月均收入 ≈ \(MoneyText.format(minor: Self.wholeYuan(monthlyAverage)))（按观察到的 \(String(format: "%.1f", observedMonths ?? 0)) 个月归一化）")
        } else if !incomes.isEmpty {
            evidence.append("记账还不满一个月，暂不给月均")
        }
        if let trend {
            evidence.append("最近 3 笔比之前 3 笔\(trend >= 0 ? "多" : "少") \(percent(abs(trend) / 100))")
        }
        if aggregates.excludedCount > 0 {
            evidence.append("\(aggregates.excludedCount) 笔外币交易没有折算汇率，未计入")
        }

        return IncomeIntelligence(
            currency: currency, occurrences: incomes.count, totalMinor: total,
            monthlyAverageMinor: monthlyAverage, observedMonths: observedMonths, sources: sources,
            regularity: regularity, medianIntervalDays: medianInterval,
            amountCoefficientOfVariation: amountCV, trendPercent: trend,
            nextExpectedAt: next, expectedRangeMinor: range, evidence: evidence
        )
    }

    /// 规律判定（文档化阈值）：间隔 CV ≤ 0.2 且金额 CV ≤ 0.15 → 规律；
    /// 间隔 CV ≤ 0.4 且金额 CV ≤ 0.6 → 较规律；否则不规律。不足 3 笔 → 样本不足。
    struct Judgement: Hashable {
        public let regularity: IncomeIntelligence.Regularity
        public let intervalCV: Double?
        public let amountCV: Double?
        public let medianIntervalDays: Int?
    }

    static func regularity(of stream: [(Date, Int64)]) -> Judgement {
        guard stream.count >= 3 else { return Judgement(regularity: .insufficientData, intervalCV: nil, amountCV: nil, medianIntervalDays: nil) }
        let sorted = stream.map { $0.0 }.sorted()
        let intervals = zip(sorted, sorted.dropFirst()).map { $1.timeIntervalSince($0) / 86_400 }
        let intervalMean = intervals.reduce(0, +) / Double(intervals.count)
        let intervalCV = intervalMean > 0 ? stdev(intervals) / intervalMean : 1
        let amounts = stream.map { Double($0.1) }
        let amountMean = amounts.reduce(0, +) / Double(amounts.count)
        let amountCV = amountMean > 0 ? stdev(amounts) / amountMean : 1
        let medianInterval = intervalMean.rounded()
        let judgement = Judgement(regularity: .irregular, intervalCV: intervalCV, amountCV: amountCV, medianIntervalDays: Int(medianInterval))
        if intervalCV <= 0.2, amountCV <= 0.15 { return Judgement(regularity: .regular, intervalCV: intervalCV, amountCV: amountCV, medianIntervalDays: Int(medianInterval)) }
        if intervalCV <= 0.4, amountCV <= 0.6 { return Judgement(regularity: .semiRegular, intervalCV: intervalCV, amountCV: amountCV, medianIntervalDays: Int(medianInterval)) }
        return judgement
    }

    private static func trend(_ amounts: [Int64]) -> Double? {
        guard amounts.count >= 6 else { return nil }
        let n = 3
        let recent = amounts.suffix(n).reduce(0, +)
        let previous = amounts.dropLast(n).suffix(n).reduce(0, +)
        guard previous > 0 else { return nil }
        return (Double(recent - previous)) / Double(previous) * 100
    }

    static func stdev(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let mean = values.reduce(0, +) / Double(values.count)
        return (values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)).squareRoot()
    }

    static func percent(_ fraction: Double) -> String { "\(Int((fraction * 100).rounded()))%" }

    /// 月均是估算值：只显示到元，不给"精确到分"的假精确。
    static func wholeYuan(_ minor: Int64) -> Int64 { (minor / 100) * 100 }
}

// MARK: - 3. 支出智能

/// 固定承诺的"可动程度"：合同类（房贷/房租/保险/学费）动不了；订阅包月类可以取消；
/// 没有信号时如实写"未分类"，不替用户判断。
public enum CommitmentFlexibility: String, Hashable, Sendable {
    case contractual
    case cancellable
    case unspecified

    public var title: String {
        switch self {
        case .contractual: return "合同类"
        case .cancellable: return "订阅类"
        case .unspecified: return "固定支出"
        }
    }
}

public struct CommitmentSummary: Hashable, Sendable {
    public let label: String
    /// 月归一化金额（周付 ×30.4375/7、季付 /3、年付 /12）。
    public let monthlyMinor: Int64
    public let intervalDays: Int
    public let flexibility: CommitmentFlexibility
    /// 来自用户登记的计划（true）还是从流水里检测出的周期（false）。
    public let isDeclared: Bool
}

public enum CycleCadence: String, Hashable, Sendable {
    case weekly, biweekly, monthly, quarterly, other

    public var title: String {
        switch self {
        case .weekly: return "每周"
        case .biweekly: return "每两周"
        case .monthly: return "每月"
        case .quarterly: return "每季度"
        case .other: return "周期性"
        }
    }

    public static func from(intervalDays: Int) -> CycleCadence {
        switch intervalDays {
        case ...10: return .weekly
        case 11...19: return .biweekly
        case 20...45: return .monthly
        case 46...100: return .quarterly
        default: return .other
        }
    }
}

public struct ExpenseCycle: Hashable, Sendable {
    public let label: String
    public let cadence: CycleCadence
    public let amountMinor: Int64
    public let occurrences: Int
}

public struct ExpenseIntelligence: Hashable, Sendable {
    public let currency: CurrencyCode
    /// 按观察月数归一化的月均支出（净退款、单日下限 0）；观察不足一个月 → nil。
    public let monthlyExpenseMinor: Int64?
    /// 月固定承诺合计（登记计划 + 检测出的月付周期，已去重）。
    public let committedMonthlyMinor: Int64
    /// 其中订阅包月类（可取消）。
    public let cancellableMonthlyMinor: Int64
    /// 月均可变支出 = 月均支出 − 固定承诺（下限 0）。
    public let variableMonthlyMinor: Int64?
    public let commitments: [CommitmentSummary]
    public let cycles: [ExpenseCycle]
    /// 最近 30 天按分类。
    public let topCategories: [SpendingSlice]
    /// 最近 30 天的异常日。
    public let anomalies: [DayAnomaly]
    /// 固定承诺占月均支出的比例；没有月均 → nil。
    public let fixedShare: Double?
    /// 观察期内最大的一笔单日净支出（压力情景的一次性冲击取它，不凭空定数）。
    public let largestDailyExpenseMinor: Int64
    public let evidence: [String]

    public var hasEnoughData: Bool { monthlyExpenseMinor != nil }
}

public enum ExpenseIntelligenceEngine {
    public static func analyze(
        aggregates: LedgerAggregates,
        categories: [CategoryRecord],
        plans: [RecurringPlan],
        series: [RecurringSeries],
        merchantNames: [MerchantID: String] = [:],
        reference: Date
    ) -> ExpenseIntelligence {
        let currency = aggregates.currency
        let calendar = aggregates.calendar
        let expenses = aggregates.expenses.filter { $0.occurredAt <= reference }
        let observedMonths = aggregates.observedMonths(reference: reference)
        let names = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })

        // 月均支出：按日净额（退款抵支出）汇总；**下限 0 取在月级**——
        // 单日退款多于支出时，多出来的部分要抵同月其它天，不能被"单日截断"吃掉。
        var daily: [Date: Int64] = [:]
        var monthlyNet: [Int: Int64] = [:]
        for t in expenses {
            guard let settled = settledMinor(for: t, base: currency) else { continue }
            let day = calendar.startOfDay(for: t.occurredAt)
            let delta = t.type == .refund ? -settled : settled
            daily[day, default: 0] = SafeInt64.adding(daily[day] ?? 0, delta)
            let comps = calendar.dateComponents([.year, .month], from: day)
            let key = (comps.year ?? 0) * 12 + (comps.month ?? 0)
            monthlyNet[key, default: 0] = SafeInt64.adding(monthlyNet[key] ?? 0, delta)
        }
        var totalNet: Int64 = 0
        var largestDay: Int64 = 0
        for (_, value) in monthlyNet { totalNet = SafeInt64.adding(totalNet, max(0, value)) }
        for (_, value) in daily { largestDay = max(largestDay, max(0, value)) }
        let monthlyExpense = observedMonths.map { SafeInt64.convertingSaturating((Double(totalNet) / $0).rounded()) }

        // 固定承诺：登记的计划（权威）+ 检测出的月付及以上周期（与计划同额的视为同一笔，不重复计）
        var commitments: [CommitmentSummary] = []
        for plan in plans where plan.isActive && plan.amountMinor > 0 && plan.currency == currency {
            let interval = monthlyIntervalDays(for: plan.cadence, reference: reference)
            let monthly = SafeInt64.convertingSaturating((Double(plan.amountMinor) * 30.4375 / Double(interval)).rounded())
            let categoryName = plan.categoryID.flatMap { names[$0] }
            commitments.append(CommitmentSummary(
                label: plan.name, monthlyMinor: monthly, intervalDays: Int(interval),
                flexibility: classify(name: plan.name, categoryName: categoryName), isDeclared: true
            ))
        }
        let commitmentSeries = commitmentSeries(series: series, plans: plans)
        var cycles: [ExpenseCycle] = []
        for s in series {
            let label = merchantNames[s.merchantID] ?? "周期支出"
            cycles.append(ExpenseCycle(
                label: label, cadence: CycleCadence.from(intervalDays: s.intervalDays),
                amountMinor: s.medianAmountMinor, occurrences: s.occurrences
            ))
            guard commitmentSeries.contains(s) else { continue }
            let monthly = SafeInt64.convertingSaturating((Double(s.medianAmountMinor) * 30.4375 / Double(s.intervalDays)).rounded())
            commitments.append(CommitmentSummary(
                label: label, monthlyMinor: monthly, intervalDays: s.intervalDays,
                flexibility: s.kind == .subscription ? .cancellable : classify(name: label, categoryName: nil),
                isDeclared: false
            ))
        }
        commitments.sort { $0.monthlyMinor > $1.monthlyMinor || ($0.monthlyMinor == $1.monthlyMinor && $0.label < $1.label) }
        cycles.sort { $0.amountMinor > $1.amountMinor || ($0.amountMinor == $1.amountMinor && $0.label < $1.label) }
        let committed = commitments.reduce(Int64(0)) { SafeInt64.adding($0, $1.monthlyMinor) }
        let cancellable = commitments.filter { $0.flexibility == .cancellable }.reduce(Int64(0)) { SafeInt64.adding($0, $1.monthlyMinor) }
        let variable = monthlyExpense.map { max(0, SafeInt64.subtracting($0, committed)) }
        let fixedShare = monthlyExpense.flatMap { $0 > 0 ? min(1, Double(committed) / Double($0)) : nil }

        let last30 = DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference)
        let topCategories = SpendingEngine.byCategory(
            transactions: expenses, categories: categories, period: last30, currency: currency
        )
        let anomalies = daily.count >= 7 ? LedgerAnalytics.anomalousDays(
            transactions: expenses, period: last30, currency: currency, timeZone: calendar.timeZone
        ) : []

        var evidence: [String] = []
        if let monthlyExpense {
            evidence.append("月均支出 ≈ \(MoneyText.format(minor: Self.wholeYuan(monthlyExpense)))，其中固定承诺 \(MoneyText.format(minor: committed))（\(percent(fixedShare ?? 0))）、可变 \(MoneyText.format(minor: Self.wholeYuan(variable ?? 0)))")
            if committed > monthlyExpense {
                evidence.append("固定承诺已超过观察到的月均支出——可能还有没记的账")
            }
            if cancellable > 0 {
                evidence.append("订阅类 \(MoneyText.format(minor: cancellable)) 是可以取消的部分")
            }
        } else {
            evidence.append(expenses.isEmpty ? "还没有支出记录" : "记账还不满一个月，暂不给月均")
        }
        if !cycles.isEmpty {
            let parts = cycles.prefix(3).map { "\($0.label) \(MoneyText.format(minor: $0.amountMinor))×\($0.cadence.title)" }
            evidence.append("周期支出：\(parts.joined(separator: "、"))")
        }
        if !anomalies.isEmpty {
            evidence.append("最近 30 天有 \(anomalies.count) 天花得明显多于平时")
        }
        if aggregates.excludedCount > 0 {
            evidence.append("\(aggregates.excludedCount) 笔外币交易没有折算汇率，未计入")
        }

        return ExpenseIntelligence(
            currency: currency, monthlyExpenseMinor: monthlyExpense,
            committedMonthlyMinor: committed, cancellableMonthlyMinor: cancellable,
            variableMonthlyMinor: variable, commitments: commitments, cycles: cycles,
            topCategories: topCategories, anomalies: anomalies, fixedShare: fixedShare,
            largestDailyExpenseMinor: largestDay, evidence: evidence
        )
    }

    /// 检测出的周期里算"固定承诺"的：间隔 ≥ 20 天（周咖啡是习惯，不是义务），
    /// 且没有同额的登记计划（同一笔钱不重复计）。
    public static func commitmentSeries(series: [RecurringSeries], plans: [RecurringPlan]) -> [RecurringSeries] {
        let declared = plans.filter { $0.isActive && $0.amountMinor > 0 }.map(\.amountMinor)
        return series.filter { s in
            s.intervalDays >= 20 && !declared.contains { abs($0 - s.medianAmountMinor) <= 1 }
        }
    }

    /// 合同类关键词（房贷/房租/保险/学费/物业）：这些不是"能取消的订阅"。
    static func classify(name: String, categoryName: String?) -> CommitmentFlexibility {
        let text = name + " " + (categoryName ?? "")
        let contractual = ["贷", "租", "保险", "保费", "学费", "物业", "水电"]
        if contractual.contains(where: text.contains) { return .contractual }
        let cancellable = ["订阅", "会员", "会员费", "包月", "套餐", "云", "音乐", "视频"]
        if categoryName == "订阅" || cancellable.contains(where: text.contains) { return .cancellable }
        return .unspecified
    }

    /// 计划节奏折成"平均多少天一次"（月付 30.4375 天）。
    static func monthlyIntervalDays(for cadence: RecurrenceCadence, reference: Date) -> Double {
        switch cadence {
        case .daily(let every): return Double(max(1, every))
        case .weekly: return 7
        case .monthly: return 30.4375
        case .quarterly: return 91.3125
        case .yearly: return 365.25
        }
    }

    static func percent(_ fraction: Double) -> String { "\(Int((fraction * 100).rounded()))%" }

    /// 月均是估算值：只显示到元，不给"精确到分"的假精确。
    static func wholeYuan(_ minor: Int64) -> Int64 { (minor / 100) * 100 }
}

// MARK: - 4. 统一快照

/// 一份可追溯的财务智能快照：所有派生视图同源于一份聚合、绑定同一账本版本。
///
/// 性质：`build(全量)` ≡ `build(部分).appending(其余)`（相同参考时刻下 income/expense/scenarios/risks 全等）。
public struct LedgerIntelligenceSnapshot: Hashable, Sendable {
    public static let modelVersion = "ledger-intel-v1"

    public struct Meta: Hashable, Sendable {
        public let ledgerVersion: Int64
        public let ledgerGeneration: Int64
        public let completeness: FinancialSnapshot.Completeness
        public let computedAt: Date
        public let reference: Date
        public let modelVersion: String
    }

    /// 构建快照所需的"非交易"上下文（计划、目标、负债、现金、底线）。
    public struct Context: Hashable, Sendable {
        public var categories: [CategoryRecord] = []
        public var plans: [RecurringPlan] = []
        public var goals: [GoalProgress] = []
        public var liabilities: [LiabilitySnapshot] = []
        /// 可动用现金（现金类账户余额合计，来自重放快照）。
        public var liquidMinor: Int64 = 0
        /// 用户认定的安全底线（nil = 不设）。
        public var bufferMinor: Int64?
        public var merchantNames: [MerchantID: String] = [:]
        public var horizonDays: Int = 90

        public init(
            categories: [CategoryRecord] = [], plans: [RecurringPlan] = [], goals: [GoalProgress] = [],
            liabilities: [LiabilitySnapshot] = [], liquidMinor: Int64 = 0, bufferMinor: Int64? = nil,
            merchantNames: [MerchantID: String] = [:], horizonDays: Int = 90
        ) {
            self.categories = categories
            self.plans = plans
            self.goals = goals
            self.liabilities = liabilities
            self.liquidMinor = liquidMinor
            self.bufferMinor = bufferMinor
            self.merchantNames = merchantNames
            self.horizonDays = horizonDays
        }
    }

    public let meta: Meta
    public let context: Context
    public let integrity: LedgerIntegritySummary
    public let aggregates: LedgerAggregates
    public let income: IncomeIntelligence
    public let expense: ExpenseIntelligence
    /// 未来 `horizonDays` 天的日期化现金流事件（固定支出 / 月供 / 预期收入）。
    public let commitments: [CashflowEvent]
    /// 基准 / 压力 / 上行三条现金路径（按事件逐日推演）。
    public let scenarios: [CashflowScenario]
    public let risks: [FinancialRisk]
    public let goalPlan: MultiGoalPlan?
    public let health: FinancialHealth

    public var isTrustworthy: Bool { meta.completeness == .complete }

    public static func build(
        aggregates: LedgerAggregates,
        context: Context,
        ledgerVersion: Int64,
        ledgerGeneration: Int64 = 0,
        integrity: LedgerIntegritySummary = .clean,
        reference: Date,
        now: Date = Date()
    ) -> LedgerIntelligenceSnapshot {
        let calendar = aggregates.calendar
        let horizon = reference.addingTimeInterval(Double(context.horizonDays) * 86_400)
        let series = RecurringEngine.detect(
            transactions: aggregates.expenses, categories: context.categories,
            currency: aggregates.currency, reference: reference
        )
        let income = IncomeIntelligenceEngine.analyze(
            aggregates: aggregates, categories: context.categories, reference: reference
        )
        let expense = ExpenseIntelligenceEngine.analyze(
            aggregates: aggregates, categories: context.categories, plans: context.plans,
            series: series, merchantNames: context.merchantNames, reference: reference
        )

        // 现金流事件：固定支出（计划 + 月付以上周期）+ 负债月供 + 收入（只有规律收入才给日期）
        var events = RecurringCommitmentEngine.upcoming(
            plans: context.plans, from: reference, days: context.horizonDays, calendar: calendar
        )
        events += RecurringCommitmentEngine.upcoming(
            series: ExpenseIntelligenceEngine.commitmentSeries(series: series, plans: context.plans),
            from: reference, days: context.horizonDays
        )
        for liability in context.liabilities where liability.outstandingMinor > 0 {
            var due = liability.paymentDueDate ?? reference.addingTimeInterval(30 * 86_400)
            if due <= reference { due = reference.addingTimeInterval(30 * 86_400) }
            var guard_ = 0
            while due <= horizon && guard_ < 12 {
                events.append(CashflowEvent(
                    date: due, kind: .debtPayment, amountMinor: max(liability.minimumPaymentDueMinor, 0),
                    label: liability.kind.displayName, source: .liability(liability.accountID)
                ))
                due = calendar.date(byAdding: .month, value: 1, to: due) ?? due
                guard_ += 1
            }
        }
        if let next = income.nextExpectedAt, let range = income.expectedRangeMinor, let interval = income.medianIntervalDays {
            var due = next
            var guard_ = 0
            while due <= horizon && guard_ < 26 {
                events.append(CashflowEvent(
                    date: due, kind: .income, amountMinor: max(range.lowerBound, 0),
                    label: "预期收入", source: .incomeModel
                ))
                due = due.addingTimeInterval(Double(max(1, interval)) * 86_400)
                guard_ += 1
            }
        }
        events.sort { ($0.date, $0.label) < ($1.date, $1.label) }

        let variableDaily = (expense.variableMonthlyMinor ?? 0) / 30
        // 压力情景的一次性冲击取**用户自己记过的最大单日支出**，不凭空定数
        let stress = CashflowAssumptions.stress(shockMinor: expense.largestDailyExpenseMinor)
        let scenarios = EventBasedCashflowSimulator.scenarios(
            openingCashMinor: context.liquidMinor, events: events, variableDailyMinor: variableDaily,
            bufferMinor: context.bufferMinor, horizonDays: min(context.horizonDays, 90),
            from: reference, calendar: calendar, stress: stress
        )
        let risks = FinancialRiskEngine.assess(
            liquidMinor: context.liquidMinor,
            monthlyFixedMinor: expense.committedMonthlyMinor,
            monthlyVariableMinor: expense.variableMonthlyMinor ?? 0,
            incomeModel: incomeModel(from: income, incomes: aggregates.incomes, currency: aggregates.currency),
            liabilities: context.liabilities, bufferMinor: context.bufferMinor,
            base: scenarios.first { $0.kind == .base }?.simulation,
            stress: scenarios.first { $0.kind == .stress }?.simulation,
            reference: reference
        )
        let goalPlan = context.goals.isEmpty ? nil : MultiGoalPlanner.plan(
            goals: context.goals,
            monthlyCapacityMinor: monthlyCapacity(income: income, expense: expense),
            reference: reference, calendar: calendar
        )
        let health = health(from: risks, hasEnoughData: expense.hasEnoughData || income.occurrences >= 3)

        return LedgerIntelligenceSnapshot(
            meta: Meta(
                ledgerVersion: ledgerVersion, ledgerGeneration: ledgerGeneration,
                completeness: integrity.isClean ? .complete : .degraded,
                computedAt: now, reference: reference, modelVersion: modelVersion
            ),
            context: context, integrity: integrity, aggregates: aggregates,
            income: income, expense: expense, commitments: events, scenarios: scenarios,
            risks: risks, goalPlan: goalPlan, health: health
        )
    }

    /// 增量：追加以**纯新增**的交易（更正/删除/冲销会让旧聚合失效，必须全量重建）。
    /// 同一参考时刻下与全量重建逐字段相等（性质测试）。
    public func appending(_ transactions: [Transaction], ledgerVersion: Int64) -> LedgerIntelligenceSnapshot {
        Self.build(
            aggregates: aggregates.appending(transactions), context: context,
            ledgerVersion: ledgerVersion, ledgerGeneration: meta.ledgerGeneration,
            integrity: integrity, reference: meta.reference, now: meta.computedAt
        )
    }

    /// 每月能存多少：规律收入的月均 − 月均支出；收入不规律时**不给**（不编）。
    static func monthlyCapacity(income: IncomeIntelligence, expense: ExpenseIntelligence) -> Int64 {
        guard let monthly = income.monthlyAverageMinor,
              income.regularity == .regular || income.regularity == .semiRegular else { return 0 }
        return max(0, SafeInt64.subtracting(monthly, expense.monthlyExpenseMinor ?? 0))
    }

    /// 与既有 IncomeModelEngine 同构的模型（供风险引擎/安全线复用）。
    static func incomeModel(
        from income: IncomeIntelligence, incomes: [Transaction], currency: CurrencyCode
    ) -> IncomeModel? {
        guard let interval = income.medianIntervalDays, let next = income.nextExpectedAt,
              let range = income.expectedRangeMinor, income.occurrences >= 3,
              income.regularity == .regular || income.regularity == .semiRegular else { return nil }
        let amounts = incomes.map { settledMinor(for: $0, base: currency) ?? 0 }
        return IncomeModel(
            medianAmountMinor: RecurringEngine.median(amounts), currency: currency,
            medianIntervalDays: interval,
            reliability: income.regularity == .regular ? .salary : .semiStable,
            occurrences: income.occurrences, nextExpectedAt: next,
            expectedLowMinor: range.lowerBound, expectedHighMinor: range.upperBound
        )
    }

    /// 健康分级：有高风险 → 有风险；只有中风险 → 需关注；否则健康；数据不够 → 数据不足。理由列风险标题。
    static func health(from risks: [FinancialRisk], hasEnoughData: Bool) -> FinancialHealth {
        let high = risks.filter { $0.severity == .high }
        if !high.isEmpty {
            return FinancialHealth(level: .atRisk, reasons: high.map(\.title).prefix(3).map { $0 })
        }
        let medium = risks.filter { $0.severity == .medium }
        if !medium.isEmpty {
            return FinancialHealth(level: .attention, reasons: medium.map(\.title).prefix(3).map { $0 })
        }
        guard hasEnoughData else {
            return FinancialHealth(level: .unknownLevel, reasons: ["记账还不满一个月，健康度要再观察"])
        }
        let infos = risks.filter { $0.severity == .info }.map(\.title).prefix(2).map { $0 }
        return FinancialHealth(
            level: .healthy,
            reasons: infos.isEmpty ? ["没有发现现金流、债务或缓冲方面的风险"] : infos
        )
    }
}
