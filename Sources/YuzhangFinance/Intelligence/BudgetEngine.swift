import Foundation
import YuzhangDomain

// 分类预算引擎（对标 YNAB Category Templates，按语账原则实现）：
//   - 预算只是"用户设的上限"，**实际支出永远由账本现算**（预算不是真值）
//   - 判断"超没超"要结合月内进度：月中花了 60% 不等于超支（要看节奏）
//   - 输出给三层用：账本页进度、控制塔预警候选、Ask 的 get_budgets 工具

public struct CategoryBudgetStatus: Hashable, Sendable {
    public enum Pace: String, Sendable {
        case onTrack      // 节奏正常
        case watch        // 偏快（超进度 10pt 以上）
        case over         // 已超预算
        case noBudget     // 未设预算（不参与）
    }

    public let categoryName: String
    public let categoryID: CategoryID
    public let budgetMinor: Int64
    public let spentMinor: Int64
    public var remainingMinor: Int64 { max(0, budgetMinor - spentMinor) }
    public var overMinor: Int64 { max(0, spentMinor - budgetMinor) }
    /// 已用比例（0…1+）。
    public var usagePercent: Double { budgetMinor > 0 ? Double(spentMinor) / Double(budgetMinor) : 0 }
    public let pace: Pace
    /// 按当前节奏外推的月末支出（月中才有意义）。
    public let projectedMonthEndMinor: Int64
    /// 剩余天数内每天还能花多少（超支则为 0）。
    public let suggestedDailyRemainingMinor: Int64
    /// 月内进度（0…1），用于解释"为什么算偏快"。
    public let monthProgressPercent: Double
}

public enum BudgetEngine {
    /// 计算各分类预算状态（仅返回设了预算的分类，按"已用比例"降序）。
    public static func statuses(
        transactions: [Transaction],
        categories: [CategoryRecord],
        budgets: [CategoryBudget],
        reference: Date,
        currency: CurrencyCode,
        calendar: Calendar
    ) -> [CategoryBudgetStatus] {
        guard !budgets.isEmpty else { return [] }
        let nameByID = Dictionary(uniqueKeysWithValues: categories.map { ($0.id, $0.name) })

        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: reference)) ?? reference
        // `+1` 秒：区间是半开的 [月初, 末端)，不加这一秒的话，
        // **"刚刚记下"的那笔**（时间戳恰好等于 reference）会被排除在本月之外——
        // 用户刚记完账，预算却不动。首页卡片那边本来就是这么写的（+1），
        // 两处口径必须一致，否则同一个数字在两张卡上不一样。
        let period = DateInterval(start: monthStart, duration: reference.timeIntervalSince(monthStart) + 1)
        let daysInMonth = calendar.range(of: .day, in: .month, for: reference)?.count ?? 30
        let dayOfMonth = calendar.component(.day, from: reference)
        let monthProgress = min(1.0, Double(dayOfMonth) / Double(daysInMonth))
        let daysLeft = max(1, daysInMonth - dayOfMonth + 1)

        // 本期各分类支出（退款冲减）
        var spentByCategory: [CategoryID: Int64] = [:]
        for transaction in transactions
        where transaction.financialStatus == .active && transaction.workflowStatus == .confirmed {
            guard transaction.amount.currency == currency,
                  containsHalfOpen(transaction.occurredAt, period),
                  let categoryID = transaction.categoryID else { continue }
            switch transaction.type {
            case .expense: spentByCategory[categoryID, default: 0] += transaction.amount.minorUnits
            case .refund: spentByCategory[categoryID, default: 0] -= transaction.amount.minorUnits
            case .income, .transfer: break
            }
        }

        return budgets.compactMap { budget -> CategoryBudgetStatus? in
            guard budget.monthlyMinor > 0 else { return nil }
            let spent = max(0, spentByCategory[budget.categoryID] ?? 0)
            let usage = Double(spent) / Double(budget.monthlyMinor)
            let pace: CategoryBudgetStatus.Pace
            if spent > budget.monthlyMinor {
                pace = .over
            } else if usage > monthProgress + 0.10 {
                pace = .watch
            } else {
                pace = .onTrack
            }
            let projected = monthProgress > 0 ? Int64((Double(spent) / monthProgress).rounded()) : spent
            let remaining = max(0, budget.monthlyMinor - spent)
            return CategoryBudgetStatus(
                categoryName: nameByID[budget.categoryID] ?? "未命名分类",
                categoryID: budget.categoryID,
                budgetMinor: budget.monthlyMinor,
                spentMinor: spent,
                pace: pace,
                projectedMonthEndMinor: projected,
                suggestedDailyRemainingMinor: remaining / Int64(daysLeft),
                monthProgressPercent: monthProgress * 100
            )
        }
        .sorted { $0.usagePercent > $1.usagePercent }
    }

    /// 超预算/偏快 → 控制塔候选（P2 洞察级，需行动但不是紧急事故）。
    /// 说明：预算超支不碰硬约束（不写 O2/O3），因此是 P2 而非 P0/P1——这是刻意的，
    /// 免得把"这个月餐饮超了"喊成"现金要击穿"。
    public static func candidates(from statuses: [CategoryBudgetStatus]) -> [IntelligenceCandidate] {
        statuses.compactMap { status in
            switch status.pace {
            case .onTrack, .noBudget:
                return nil
            case .watch:
                let overPercent = Int((status.usagePercent - status.monthProgressPercent / 100) * 100)
                return IntelligenceCandidate(
                    source: "budget",
                    title: "「\(status.categoryName)」花得比计划快",
                    detail: String(format: "已用 %.0f%%（月内进度 %.0f%%），剩余 ¥%.0f",
                                   status.usagePercent * 100, status.monthProgressPercent,
                                   Double(status.remainingMinor) / 100),
                    priority: .p2,
                    materiality: min(1.0, status.usagePercent),
                    interventionValue: 0.6,
                    requiresAction: true,
                    evidenceCount: 3,
                    episodeKey: "budget-\(status.categoryID.rawValue.uuidString)"
                )
            case .over:
                return IntelligenceCandidate(
                    source: "budget",
                    title: "「\(status.categoryName)」已超预算",
                    detail: String(format: "超支 ¥%.0f（预算 ¥%.0f，已花 ¥%.0f）",
                                   Double(status.overMinor) / 100, Double(status.budgetMinor) / 100,
                                   Double(status.spentMinor) / 100),
                    priority: .p2,
                    materiality: 1.0,
                    interventionValue: 0.7,
                    requiresAction: true,
                    evidenceCount: 3,
                    episodeKey: "budget-over-\(status.categoryID.rawValue.uuidString)"
                )
            }
        }
    }
}
