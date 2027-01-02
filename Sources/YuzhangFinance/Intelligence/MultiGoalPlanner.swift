import Foundation
import YuzhangDomain
import YuzhangShared

// 审计 P1「Multi-goal Planning Engine」。此前每个目标**各算各的**：
// "每月需存"直接相加进 Safe-to-Spend，却没有回答"加起来你存得起吗"。
//
// 这里把"能存的"当预算分配给各目标：截止日近的先保、没截止日的拿剩余；
// 加起来超过能力 → 明确说哪个来不及、差多少（而不是每个都显示"进度正常"）。
// 纯只读（INV-06）。

public struct GoalAllocation: Hashable, Sendable, Identifiable {
    public var id: GoalID { goalID }
    public let goalID: GoalID
    public let name: String
    public let remainingMinor: Int64
    /// 按目标自己节奏需要的月存。
    public let requiredMonthlyMinor: Int64?
    /// 这次分配到的月存。
    public let allocatedMonthlyMinor: Int64
    /// 按分配额存，几个月能存到（nil = 每月 0，或目标已完成）。
    public let projectedCompletionMonths: Int?
    /// 按分配额能否在截止日前存到（无截止日的目标：分到钱就算可行）。
    public let feasible: Bool
}

public struct MultiGoalPlan: Hashable, Sendable {
    public let allocations: [GoalAllocation]
    public let totalRequiredMonthlyMinor: Int64
    public let monthlyCapacityMinor: Int64
    /// 需求超出能力的差额（分/月）。
    public let shortfallMinor: Int64
    public let feasible: Bool
    /// 一句人话结论。
    public let conclusion: String
}

public enum MultiGoalPlanner {
    /// - `monthlyCapacityMinor`：每月能存多少（收入 − 固定支出 − 日常 − 缓冲），由调用方按统一口径算；
    /// - `progress`：各目标的进度（`requiredMonthlyMinor` 来自 GoalEngine 的节奏估算）。
    public static func plan(
        goals progress: [GoalProgress], monthlyCapacityMinor: Int64, reference: Date, calendar: Calendar
    ) -> MultiGoalPlan {
        let capacity = max(0, monthlyCapacityMinor)
        // 已完成的目标（remaining == 0）不再需要月存，不该占预算；求和用饱和加法防溢出。
        func effectiveRequired(_ p: GoalProgress) -> Int64 {
            p.remainingMinor > 0 ? max(0, p.requiredMonthlyMinor ?? 0) : 0
        }
        let totalRequired = progress.reduce(Int64(0)) { SafeInt64.adding($0, effectiveRequired($1)) }
        let feasible = totalRequired <= capacity

        // 排序：有截止日的按截止日近→远；没截止日的排最后。
        let ordered = progress.sorted { a, b in
            switch (a.goal.deadline, b.goal.deadline) {
            case let (x?, y?): return x < y
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return a.goal.createdAt < b.goal.createdAt
            }
        }

        var remaining = capacity
        var allocations: [GoalAllocation] = []
        for p in ordered {
            let required = effectiveRequired(p)
            let allocated = min(required, remaining)
            remaining -= allocated
            let monthsLeft: Int? = p.goal.deadline.flatMap { deadline in
                calendar.dateComponents([.month], from: reference, to: deadline).month.map { max(0, $0) }
            }
            let projected: Int? = allocated > 0 ? Int((Double(p.remainingMinor) / Double(allocated)).rounded(.up)) : nil
            let goalFeasible: Bool
            if let monthsLeft {
                goalFeasible = p.remainingMinor == 0 || (projected.map { $0 <= monthsLeft } ?? false)
            } else {
                goalFeasible = allocated >= required
            }
            allocations.append(GoalAllocation(
                goalID: p.goal.id, name: p.goal.name, remainingMinor: p.remainingMinor,
                requiredMonthlyMinor: p.requiredMonthlyMinor, allocatedMonthlyMinor: allocated,
                projectedCompletionMonths: p.remainingMinor == 0 ? 0 : projected, feasible: goalFeasible
            ))
        }
        // 保持与输入顺序一致，方便界面对照
        let order = Dictionary(uniqueKeysWithValues: progress.enumerated().map { ($1.goal.id, $0) })
        allocations.sort { (order[$0.goalID] ?? 0) < (order[$1.goalID] ?? 0) }

        let conclusion: String
        if progress.isEmpty {
            conclusion = "还没有目标。"
        } else if feasible {
            conclusion = "\(progress.count) 个目标每月共需存 \(MoneyText.format(minor: totalRequired))，在可存的 \(MoneyText.format(minor: capacity)) 以内，都来得及。"
        } else {
            let late = allocations.filter { !$0.feasible }.map(\.name)
            conclusion = "每月能存 \(MoneyText.format(minor: capacity))，但 \(progress.count) 个目标共需 \(MoneyText.format(minor: totalRequired))，差 \(MoneyText.format(minor: SafeInt64.subtracting(totalRequired, capacity)))"
                + (late.isEmpty ? "。" : "：\("「" + late.joined(separator: "」「") + "」")按现在的速度来不及——延后截止日、降额，或先保最要紧的那个。")
        }
        return MultiGoalPlan(
            allocations: allocations, totalRequiredMonthlyMinor: totalRequired,
            monthlyCapacityMinor: capacity, shortfallMinor: max(0, totalRequired - capacity),
            feasible: feasible, conclusion: conclusion
        )
    }
}
