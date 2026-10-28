import Foundation
import YuzhangDomain

/// **支出节奏的唯一实现**（B-16）。
///
/// 审计指出的问题不是"某个公式错了"，而是同一件事在多个引擎里各写一遍：
///   · 购买决策用"最近 30 天支出 / 30"；
///   · 首页 Safe-to-Spend 用"本月至今支出 / 已过天数 × 剩余天数"。
/// 两个节奏来源不同 → 同一个用户的"未来支出"在两个入口必然不同。
/// 更糟的是本月至今在月初极不稳定（第 1 天除以 1 天，一天的消费被外推成整月）。
///
/// 现在统一为**同一份日均支出**（最近 30 天，固定窗口），两个引擎只是乘上各自的horizon：
///   · 首页要的是"本月剩余天"→ `restOfMonthRisk`；
///   · 购买决策要的是"未来 30 天"→ `next30DaysRoutine`。
public enum SpendingPace {
    /// 日均支出（本币 minor/day）。窗口固定 30 天，不随"本月过了几天"抖动。
    public static func dailyExpense(
        transactions: [Transaction],
        reference: Date,
        currency: CurrencyCode,
        lookbackDays: Int = 30
    ) -> Double {
        let days = max(1, lookbackDays)
        let interval = DateInterval(start: reference.addingTimeInterval(-Double(days) * 86_400), end: reference)
        var total: Int64 = 0
        for t in transactions {
            guard t.countsTowardTotals, t.amount.currency == currency,
                  t.type == .expense || t.type == .refund,
                  containsHalfOpen(t.occurredAt, interval) else { continue }
            total += t.type == .refund ? -t.amount.minorUnits : t.amount.minorUnits
        }
        guard total > 0 else { return 0 }
        return Double(total) / Double(days)
    }

    /// 近 30 天**逐日支出的标准差**（C-22：集中付款的波动必须能被看见）。
    /// 与日均支出同一窗口，避免"均值来自一个窗口、波动来自另一个窗口"。
    public static func dailyExpenseVolatility(
        transactions: [Transaction],
        reference: Date,
        currency: CurrencyCode,
        lookbackDays: Int = 30
    ) -> Double {
        let days = max(1, lookbackDays)
        let start = reference.addingTimeInterval(-Double(days) * 86_400)
        // **单遍分桶**：早先是 30×n 次扫描（每个"日窗口"都遍历全部交易）。
        // 10 万笔时那是 300 万次比较；分桶后是一次遍历 + 30 项统计。
        var buckets = [Double](repeating: 0, count: days)
        for t in transactions {
            guard t.countsTowardTotals, t.amount.currency == currency,
                  t.type == .expense || t.type == .refund else { continue }
            let offset = Int(t.occurredAt.timeIntervalSince(start) / 86_400)
            guard offset >= 0, offset < days else { continue }
            buckets[offset] += t.type == .refund
                ? -Double(t.amount.minorUnits) : Double(t.amount.minorUnits)
        }
        let daily = buckets.map { max(0, $0) }
        let count = Double(daily.count)
        guard count > 0 else { return 0 }
        let mean = daily.reduce(0, +) / count
        return (daily.reduce(0) { $0 + pow($1 - mean, 2) } / count).squareRoot()
    }

    /// 本月剩余天（含今天）的日常支出预计；没有任何支出记录时返回 nil（不假精确）。
    public static func restOfMonthRisk(
        transactions: [Transaction],
        reference: Date,
        currency: CurrencyCode,
        calendar: Calendar = .current
    ) -> Int64? {
        let pace = dailyExpense(transactions: transactions, reference: reference, currency: currency)
        guard pace > 0 else { return nil }
        let daysLeft = max(1, (calendar.range(of: .day, in: .month, for: reference)?.count ?? 30)
            - calendar.component(.day, from: reference) + 1)
        return Int64((pace * Double(daysLeft)).rounded())
    }

    /// 未来 N 天（默认 30）的日常支出预计；没有支出记录时返回 0（决策侧需要可加的数字）。
    public static func nextNDaysRoutine(
        transactions: [Transaction],
        reference: Date,
        currency: CurrencyCode,
        days: Int = 30
    ) -> Int64 {
        Int64((dailyExpense(transactions: transactions, reference: reference, currency: currency) * Double(days)).rounded())
    }
}
