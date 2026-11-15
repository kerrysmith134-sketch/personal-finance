import Foundation
import YuzhangDomain
import YuzhangShared

// **预算建议引擎**：按"你实际怎么花 + 你的目标"自动算出该给多少额度。
//
// ## 为什么要它（用户原话）
//
// > "预算现在太传统了，点开每一步设置分项设置预算，这和我们整体的 app 自动、
// >  智能不匹配，升级为根据目标和消费自动生成建议的预算。"
//
// 此前每个分类的上限都要用户手填——而那正是"复杂留给用户"的**反面**：
// 用户既不知道合理数是多少（填高了没约束、填低了天天报警），
// 又得逐个分类填一遍。
//
// ## 三条设计原则
//
// 1. **建议不是事实**：引擎只**建议**，采纳与否由用户决定；写入仍走唯一的
//    `setCategoryBudget`（账本永远是唯一真值源，INV-02）。
// 2. **数据不够就明说，不编数**：只有一个月的记录时，说"再看一个月"，
//    而不是拿一个月当常态（那会给出一个看起来精确、其实武断的数）。
// 3. **每条建议都能解释**：依据（哪几个月、什么口径）与限制（被可用额度收紧）
//    都写在 `explanation` 里——用户要能核对，而不是"AI 说了算"。
public struct BudgetSuggestion: Hashable, Sendable {
    public let categoryID: CategoryID
    public let categoryName: String
    public let suggestedMinor: Int64
    /// 参与计算的"有消费月份"数。
    public let activeMonths: Int
    /// 观察窗口（月）。
    public let windowMonths: Int
    /// 置信度（随活跃月份数增长，上限 0.95）。
    public let confidence: Double
    /// 给用户的一句话：为什么是这个数。
    public let explanation: String
}

public struct BudgetSuggestionPlan: Sendable {
    /// 数据不够、暂不建议的分类（**如实列出**，而不是悄悄不出现）。
    public struct NeedsMoreData: Hashable, Sendable {
        public let categoryName: String
        public let activeMonths: Int
        public let requiredMonths: Int
    }

    public let suggestions: [BudgetSuggestion]
    public let needsMoreData: [NeedsMoreData]
    public let totalSuggestedMinor: Int64
    /// 可用于支出的月度额度（nil = 不知道收入，因此**不做上限**）。
    public let availableMinor: Int64?
    /// 目标月供合计（解释"为什么被收紧"时要用）。
    public let goalCommitmentMinor: Int64
    /// 是否因可用额度不足而被整体收紧。
    public let scaledBecauseOfCap: Bool
    /// 一句总说明（nil = 一切正常，无需解释）。
    public let note: String?
}

public enum BudgetSuggestionEngine {

    /// 观察窗口：最近 3 个**完整**月。
    ///
    /// 为什么排除当月：当月还没过完，直接比较会把"月中"当成"花得少"，
    /// 从而给出偏低的建议。（月内进度用于"偏快/超支"判断，不用于定额度。）
    public static let windowMonths = 3

    /// 至少要有几个"有消费的月份"才给建议。
    ///
    /// 1 个月不足以代表常态；给一个基于单月的数会让用户以为它是经过判断的。
    public static let minimumActiveMonths = 2

    /// 建议额度取整到「元」的档位：小额取 10 元、大额取 50 元。
    ///
    /// 为什么取整：记账的用户面对 ¥1,237.46 这样的"预算上限"只会觉得是机器算的；
    /// ¥1,200 才是人能记住、能执行的目标。取整**向下**，避免取整后反而超出可用额度。
    public static func humanRounding(forMinor minor: Int64) -> Int64 {
        let step: Int64 = minor >= 100_000 ? 5_000 : 1_000   // ¥1000 以上按 50 元、以下按 10 元
        guard step > 0 else { return minor }
        return (minor / step) * step
    }

    public static func plan(
        transactions: [Transaction],
        categories: [CategoryRecord],
        goals: [GoalDefinition],
        incomeModel: IncomeModel?,
        now: Date,
        calendar: Calendar,
        currency: CurrencyCode,
        reference: Date? = nil
    ) -> BudgetSuggestionPlan {
        let now = reference ?? now
        let windows = monthWindows(now: now, calendar: calendar, count: windowMonths)

        // 分类名：只考虑支出分类（收入分类不该有支出预算）。
        let expenseCategories = categories.filter { $0.kind == .expense }
        let nameByID = Dictionary(uniqueKeysWithValues: expenseCategories.map { ($0.id, $0.name) })

        // 逐分类统计每个窗口月的支出净额（退款抵扣）。
        var totalsByCategory: [CategoryID: [Int64]] = [:]
        for transaction in transactions {
            guard transaction.countsTowardTotals,
                  transaction.amount.currency == currency,
                  let categoryID = transaction.categoryID,
                  nameByID[categoryID] != nil else { continue }
            guard let windowIndex = windows.firstIndex(where: { $0.contains(transaction.occurredAt) }) else { continue }
            var months = totalsByCategory[categoryID] ?? Array(repeating: 0, count: windows.count)
            // 与 CashflowEngine 同口径：支出加、退款减，收入/转账不计入分类支出。
            switch transaction.type {
            case .expense: months[windowIndex] = SafeInt64.adding(months[windowIndex] ?? 0, transaction.amount.minorUnits)
            case .refund: months[windowIndex] -= transaction.amount.minorUnits
            case .income, .transfer, .adjustment: break
            }
            totalsByCategory[categoryID] = months
        }

        var suggestions: [BudgetSuggestion] = []
        var needsMoreData: [BudgetSuggestionPlan.NeedsMoreData] = []
        for (categoryID, months) in totalsByCategory {
            let active = months.filter { $0 > 0 }
            let name = nameByID[categoryID] ?? CategoryFallback.name
            guard active.count >= minimumActiveMonths else {
                needsMoreData.append(BudgetSuggestionPlan.NeedsMoreData(
                    categoryName: name, activeMonths: active.count, requiredMonths: minimumActiveMonths
                ))
                continue
            }
            // **中位数**（而不是平均）：一次大额采购不该把之后每个月的额度都抬高。
            let raw = median(active)
            let rounded = humanRounding(forMinor: raw)
            guard rounded > 0 else { continue }
            let confidence = min(0.95, 0.4 + 0.15 * Double(active.count))
            suggestions.append(BudgetSuggestion(
                categoryID: categoryID, categoryName: name,
                suggestedMinor: rounded,
                activeMonths: active.count, windowMonths: windows.count,
                confidence: confidence,
                explanation: "按最近 \(windows.count) 个月里有消费的 \(active.count) 个月的中位水平"
            ))
        }
        suggestions.sort { $0.suggestedMinor > $1.suggestedMinor }

        // 可用额度：收入估算 − 目标月供。
        // 收入未知时**不做上限**（不编一个收入出来）。
        let goalCommitment = goals.compactMap {
            GoalEngine.progress(goal: $0, transactions: transactions, reference: now).requiredMonthlyMinor
        }.reduce(Int64(0)) { SafeInt64.adding($0, $1) }
        let monthlyIncome: Int64? = {
            guard let incomeModel, incomeModel.currency == currency, incomeModel.medianAmountMinor > 0 else { return nil }
            let days = max(14, incomeModel.medianIntervalDays)
            return SafeInt64.convertingSaturating((Double(incomeModel.medianAmountMinor) * 30.0 / Double(days)).rounded())
        }()
        let available: Int64? = monthlyIncome.map { max(0, $0 - goalCommitment) }

        var notes: [String] = []
        var scaled = false
        var finalSuggestions = suggestions
        if let available, available > 0 {
            let total = SafeInt64.sum(suggestions.map(\.suggestedMinor))
            if total > available {
                scaled = true
                finalSuggestions = suggestions.map { suggestion in
                    let share = Double(suggestion.suggestedMinor) / Double(total)
                    let scaledMinor = humanRounding(forMinor: SafeInt64.convertingSaturating((Double(available) * share).rounded()))
                    return BudgetSuggestion(
                        categoryID: suggestion.categoryID, categoryName: suggestion.categoryName,
                        suggestedMinor: max(0, scaledMinor),
                        activeMonths: suggestion.activeMonths, windowMonths: suggestion.windowMonths,
                        confidence: suggestion.confidence,
                        explanation: suggestion.explanation
                            + "；已按可用额度收紧（收入 − 目标月供 = \(MoneyText.format(minor: available))）"
                    )
                }.filter { $0.suggestedMinor > 0 }
                notes.append(
                    "按你的消费算出的合计超过可用额度（收入约 \(MoneyText.format(minor: monthlyIncome ?? 0))"
                        + " − 目标月供 \(MoneyText.format(minor: goalCommitment))），已整体下调。"
                )
            }
        } else if let available, available == 0, !suggestions.isEmpty {
            notes.append("收入与目标月供相抵后没有可分配额度，下面的建议仅供参考。")
        }

        if !needsMoreData.isEmpty {
            let names = needsMoreData.map(\.categoryName).prefix(3).joined(separator: "、")
            notes.append(
                "\(names)\(needsMoreData.count > 3 ? " 等" : "")只有 \(needsMoreData.map(\.activeMonths).max() ?? 0) 个月记录，"
                    + "再看 \(minimumActiveMonths) 个月才好定额度——现在给数会是武断的。"
            )
        }

        return BudgetSuggestionPlan(
            suggestions: finalSuggestions,
            needsMoreData: needsMoreData.sorted { $0.categoryName < $1.categoryName },
            totalSuggestedMinor: finalSuggestions.reduce(Int64(0)) { $0 + $1.suggestedMinor },
            availableMinor: available,
            goalCommitmentMinor: goalCommitment,
            scaledBecauseOfCap: scaled,
            note: notes.isEmpty ? nil : notes.joined(separator: " ")
        )
    }

    /// 最近 `count` 个**完整**月的时间区间（按时间升序）。
    static func monthWindows(now: Date, calendar: Calendar, count: Int) -> [DateInterval] {
        guard let thisMonthStart = calendar.date(
            from: calendar.dateComponents([.year, .month], from: now)
        ) else { return [] }
        return (1...count).reversed().compactMap { offset -> DateInterval? in
            guard let start = calendar.date(byAdding: .month, value: -offset, to: thisMonthStart),
                  let end = calendar.date(byAdding: .month, value: 1, to: start) else { return nil }
            return DateInterval(start: start, end: end)
        }
    }

    /// 中位数（偶数个取中间两者的平均，取整到分）。
    static func median(_ values: [Int64]) -> Int64 {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        if sorted.count % 2 == 1 { return sorted[middle] }
        return Int64((Double(sorted[middle - 1]) + Double(sorted[middle])) / 2.0)
    }
}
