import Foundation
import YuzhangDomain
import YuzhangShared

// Ledger 分析层（账本页的统计与洞察来源）：确定性、可解释、无假精确。
// 规格里「统计」不是装饰 —— 它是 AI 洞见的输入（趋势/结构/异常/节奏），
// 因此全部由引擎产出、可被 Ask 与 Profile 复用，而不是在 UI 里临时算。

public struct MonthlyPoint: Hashable, Sendable {
    public let monthStart: Date
    public let incomeMinor: Int64
    public let expenseMinor: Int64
    public var netMinor: Int64 { incomeMinor - expenseMinor }
}

public struct CategoryTrend: Hashable, Sendable {
    public let name: String
    public let currentMinor: Int64
    public let previousMinor: Int64
    /// 环比变化百分比（上月为 0 时 nil：不编造「增长 ∞%」）。
    public let changePercent: Double?
    /// 占本期支出的比例。
    public let sharePercent: Double
}

public struct MerchantRank: Hashable, Sendable {
    public let name: String
    public let amountMinor: Int64
    public let count: Int
}

public struct WeekdayProfile: Hashable, Sendable {
    public let weekdayDailyMinor: Int64
    public let weekendDailyMinor: Int64
    /// 周末/工作日日均；样本不足时 nil。
    public let ratio: Double?
}

public struct DayAnomaly: Hashable, Sendable {
    public let day: Date
    public let amountMinor: Int64
    public let baselineMinor: Int64
    /// 相对基线的倍数。
    public let multiple: Double
}

public struct SavingsCurvePoint: Hashable, Sendable {
    public let day: Date
    /// 累计结余（可为负）。
    public let cumulativeMinor: Int64
}

public enum LedgerAnalytics {
    /// 退款冲减支出、转账中性（与 CashflowEngine 口径一致）。
    /// 返回 (income, expense) 两项原始累计。
    static func sums(_ transactions: [Transaction], in interval: DateInterval, currency: CurrencyCode) -> (income: Int64, expense: Int64) {
        var income: Int64 = 0
        var expense: Int64 = 0
        for t in transactions where t.countsTowardTotals {
            guard containsHalfOpen(t.occurredAt, interval) else { continue }
            guard let settled = settledMinor(for: t, base: currency) else { continue }
            switch t.type {
            case .income: income = SafeInt64.adding(income, settled)
            case .expense: expense = SafeInt64.adding(expense, settled)
            case .refund: expense = SafeInt64.subtracting(expense, settled)
            case .transfer, .adjustment: break // 转账中性（INV）；校准改余额不改收支
            }
        }
        return (income, max(0, expense))
    }

    /// 近 N 个月逐月收支（含本月；按时间升序）。
    public static func monthlySeries(
        transactions: [Transaction],
        months: Int = 6,
        reference: Date,
        currency: CurrencyCode,
        calendar: Calendar
    ) -> [MonthlyPoint] {
        guard let thisMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: reference)) else { return [] }
        return (0..<max(1, months)).reversed().compactMap { offset -> MonthlyPoint? in
            guard let start = calendar.date(byAdding: .month, value: -offset, to: thisMonth),
                  let end = calendar.date(byAdding: .month, value: 1, to: start) else { return nil }
            // 本月只统计到当前时刻，避免把「未来」算成 0 支出而显得异常
            let upper = end > reference ? reference : end
            let interval = DateInterval(start: start, end: max(start, upper))
            let s = sums(transactions, in: interval, currency: currency)
            return MonthlyPoint(monthStart: start, incomeMinor: s.income, expenseMinor: s.expense)
        }
    }

    /// 分类环比（当期 vs 上一期同长度区间），按当期金额降序。
    public static func categoryTrends(
        transactions: [Transaction],
        categories: [CategoryRecord],
        current: DateInterval,
        previous: DateInterval,
        currency: CurrencyCode,
        limit: Int = 8
    ) -> [CategoryTrend] {
        let nameByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })
        func bucket(_ interval: DateInterval) -> [String: Int64] {
            var result: [String: Int64] = [:]
            for t in transactions where t.countsTowardTotals {
                guard t.type == .expense,
                      containsHalfOpen(t.occurredAt, interval),
                      let settled = settledMinor(for: t, base: currency) else { continue }
                let name = t.categoryID.flatMap { nameByID[$0] } ?? Knowledge.fallbackCategory
                result[name] = SafeInt64.adding(result[name] ?? 0, settled)
            }
            return result
        }
        let now = bucket(current)
        let before = bucket(previous)
        let total = SafeInt64.sum(now.values)
        return now
            .map { name, amount in
                CategoryTrend(
                    name: name,
                    currentMinor: amount,
                    previousMinor: before[name] ?? 0,
                    changePercent: (before[name].map { $0 > 0 ? Double(amount - $0) / Double($0) * 100 : nil }) ?? nil,
                    sharePercent: total > 0 ? Double(amount) / Double(total) * 100 : 0
                )
            }
            .sorted { $0.currentMinor > $1.currentMinor }
            .prefix(limit)
            .map { $0 }
    }

    /// 消费去向排行（按金额）。
    public static func topMerchants(
        transactions: [Transaction],
        merchantNames: [MerchantID: String],
        period: DateInterval,
        currency: CurrencyCode,
        limit: Int = 5
    ) -> [MerchantRank] {
        var byName: [String: (amount: Int64, count: Int)] = [:]
        for t in transactions where t.countsTowardTotals {
            guard t.type == .expense,
                  containsHalfOpen(t.occurredAt, period),
                  let settled = settledMinor(for: t, base: currency),
                  let mid = t.merchantID, let name = merchantNames[mid] else { continue }
            var entry = byName[name] ?? (0, 0)
            entry.amount = SafeInt64.adding(entry.amount, settled)
            entry.count += 1
            byName[name] = entry
        }
        return byName
            .map { MerchantRank(name: $0.key, amountMinor: $0.value.amount, count: $0.value.count) }
            .sorted { $0.amountMinor > $1.amountMinor }
            .prefix(limit)
            .map { $0 }
    }

    /// 消费节奏：工作日 vs 周末日均（按实际天数归一，样本不足返回 nil ratio）。
    public static func weekdayProfile(
        transactions: [Transaction],
        period: DateInterval,
        currency: CurrencyCode,
        timeZone: TimeZone
    ) -> WeekdayProfile {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var weekdayTotal: Int64 = 0, weekdayDays = 0, weekendTotal: Int64 = 0, weekendDays = 0
        var dayBuckets: [Date: Int64] = [:]
        for t in transactions where t.countsTowardTotals {
            guard t.type == .expense,
                  containsHalfOpen(t.occurredAt, period),
                  let settled = settledMinor(for: t, base: currency) else { continue }
            dayBuckets[calendar.startOfDay(for: t.occurredAt)] = SafeInt64.adding(dayBuckets[calendar.startOfDay(for: t.occurredAt)] ?? 0, settled)
        }
        for (day, total) in dayBuckets {
            let weekday = calendar.component(.weekday, from: day)
            if weekday == 1 || weekday == 7 { weekendTotal = SafeInt64.adding(weekendTotal, total); weekendDays += 1 }
            else { weekdayTotal = SafeInt64.adding(weekdayTotal, total); weekdayDays += 1 }
        }
        let weekdayAvg = weekdayDays > 0 ? weekdayTotal / Int64(weekdayDays) : 0
        let weekendAvg = weekendDays > 0 ? weekendTotal / Int64(weekendDays) : 0
        let ratio: Double? = (weekdayDays >= 3 && weekendDays >= 2 && weekdayAvg > 0)
            ? Double(weekendAvg) / Double(weekdayAvg) : nil
        return WeekdayProfile(weekdayDailyMinor: weekdayAvg, weekendDailyMinor: weekendAvg, ratio: ratio)
    }

    /// 异常日：单日支出超过「有支出日的中位数」的 k 倍（冷启动样本不足则返回空）。
    public static func anomalousDays(
        transactions: [Transaction],
        period: DateInterval,
        currency: CurrencyCode,
        timeZone: TimeZone,
        baselineMultiplier: Double = 2.0,
        minSampleDays: Int = 7,
        limit: Int = 3
    ) -> [DayAnomaly] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var dayBuckets: [Date: Int64] = [:]
        for t in transactions where t.countsTowardTotals {
            guard t.type == .expense,
                  containsHalfOpen(t.occurredAt, period),
                  let settled = settledMinor(for: t, base: currency) else { continue }
            dayBuckets[calendar.startOfDay(for: t.occurredAt)] = SafeInt64.adding(dayBuckets[calendar.startOfDay(for: t.occurredAt)] ?? 0, settled)
        }
        let amounts = dayBuckets.values.sorted()
        guard amounts.count >= minSampleDays else { return [] }   // 冷启动不出强异常
        let median = amounts[amounts.count / 2]
        guard median > 0 else { return [] }
        return dayBuckets
            .filter { Double($0.value) >= Double(median) * baselineMultiplier }
            .map { DayAnomaly(day: $0.key, amountMinor: $0.value, baselineMinor: median,
                              multiple: Double($0.value) / Double(median)) }
            .sorted { $0.multiple > $1.multiple }
            .prefix(limit)
            .map { $0 }
    }

    /// 累计结余曲线（储蓄是如何一点点攒起来的）。
    public static func savingsCurve(
        transactions: [Transaction],
        period: DateInterval,
        currency: CurrencyCode,
        timeZone: TimeZone
    ) -> [SavingsCurvePoint] {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        var daily: [Date: Int64] = [:]
        for t in transactions where t.countsTowardTotals {
            guard containsHalfOpen(t.occurredAt, period),
                  let settled = settledMinor(for: t, base: currency) else { continue }
            let day = calendar.startOfDay(for: t.occurredAt)
            switch t.type {
            case .income: daily[day] = SafeInt64.adding(daily[day] ?? 0, settled)
            case .expense: daily[day] = SafeInt64.subtracting(daily[day] ?? 0, settled)
            case .refund: daily[day] = SafeInt64.adding(daily[day] ?? 0, settled)
            case .transfer, .adjustment: break // 转账中性；校准改余额不是储蓄流水
            }
        }
        guard !daily.isEmpty else { return [] }
        var cumulative: Int64 = 0
        return daily.keys.sorted().map { day in
            cumulative = SafeInt64.adding(cumulative, daily[day] ?? 0)
            return SavingsCurvePoint(day: day, cumulativeMinor: cumulative)
        }
    }
}

// MARK: - 支出趋势（随所选周期变化的时间序列）

/// 支出趋势点：按日或按月分桶。
/// 为什么需要它：原先「近 7 天支出」是写死的 7 天，与页面顶部的周期选择器矛盾——
/// 用户选了「今年」却看到 7 天图，这是最刺眼的逻辑错乱。趋势必须跟随周期。
public struct SpendingTrendPoint: Hashable, Sendable {
    public let date: Date
    public let amountMinor: Int64
}

public enum TrendGranularity: String, Sendable {
    case day
    case month
}

public extension LedgerAnalytics {
    /// 按周期生成支出趋势：短期按日、长期按月（避免今年画出 365 根柱子）。
    /// 空桶也会返回（图表需要连续的时间轴，否则会误导为"那天没数据"= 没有柱子）。
    static func spendingTrend(
        transactions: [Transaction],
        period: DateInterval,
        granularity: TrendGranularity,
        currency: CurrencyCode,
        reference: Date,
        calendar: Calendar
    ) -> [SpendingTrendPoint] {
        let expenseByDay: [Date: Int64] = {
            var buckets: [Date: Int64] = [:]
            for t in transactions where t.countsTowardTotals {
                // 退款要**冲减当天**的支出：此前这里只收 `.expense`，
                // 于是趋势图上的柱子加起来比它上方的"支出合计"多出退款那一笔
                // （同一页两个数不一致，用户一眼就能看到）。与 CashflowEngine 口径一致。
                guard t.type == .expense || t.type == .refund,
                      containsHalfOpen(t.occurredAt, period),
                      let settled = settledMinor(for: t, base: currency) else { continue }
                let signed = t.type == .refund ? -settled : settled
                buckets[calendar.startOfDay(for: t.occurredAt)] = SafeInt64.adding(buckets[calendar.startOfDay(for: t.occurredAt)] ?? 0, signed)
            }
            return buckets
        }()

        switch granularity {
        case .day:
            var points: [SpendingTrendPoint] = []
            var day = calendar.startOfDay(for: period.start)
            let end = min(calendar.startOfDay(for: period.end), calendar.startOfDay(for: reference))
            while day <= end {
                points.append(SpendingTrendPoint(date: day, amountMinor: expenseByDay[day] ?? 0))
                guard let next = calendar.date(byAdding: .day, value: 1, to: day) else { break }
                day = next
            }
            return points

        case .month:
            // 按月聚合：以月首为桶
            var byMonth: [Date: Int64] = [:]
            for (day, amount) in expenseByDay {
                guard let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: day)) else { continue }
                byMonth[monthStart] = SafeInt64.adding(byMonth[monthStart] ?? 0, amount)
            }
            var points: [SpendingTrendPoint] = []
            guard let firstMonth = calendar.date(from: calendar.dateComponents([.year, .month], from: period.start)) else { return [] }
            var month = firstMonth
            while month <= period.end {
                points.append(SpendingTrendPoint(date: month, amountMinor: byMonth[month] ?? 0))
                guard let next = calendar.date(byAdding: .month, value: 1, to: month) else { break }
                month = next
            }
            return points
        }
    }
}
