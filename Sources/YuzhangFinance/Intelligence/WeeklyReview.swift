import Foundation
import YuzhangDomain

// 每周 Review（Chief-of-Staff v0 的产品面）：30 秒读完的固定结构。
// 所有数字由引擎计算；LLM（Phase 5b）只负责把这段结构化摘要说得更像人话。

public struct WeeklyReview: Hashable, Sendable {
    public struct Section: Hashable, Sendable {
        public let title: String
        public let lines: [String]
    }

    public let weekLabel: String
    public let sections: [WeeklyReview.Section]
    public let isAllClear: Bool
}

public enum WeeklyReviewEngine {
    /// 近 7 天 vs 再前 7 天。sections 顺序冻结：收支 → 变化 → 目标 → 下周预告。
    public static func weekly(
        transactions: [Transaction],
        goals: [GoalDefinition],
        recurring: [RecurringSeries],
        reference: Date,
        currency: CurrencyCode,
        timeZone: TimeZone
    ) -> WeeklyReview {
        let current = DateInterval(start: reference.addingTimeInterval(-7 * 86_400), duration: 7 * 86_400)
        let previous = DateInterval(start: reference.addingTimeInterval(-14 * 86_400), duration: 7 * 86_400)
        let thisWeek = CashflowEngine.cashflow(transactions: transactions, period: current, currency: currency)
        let lastWeek = CashflowEngine.cashflow(transactions: transactions, period: previous, currency: currency)

        var sections: [WeeklyReview.Section] = []

        // ① 收支
        let formatter = DateFormatter()
        formatter.dateFormat = "M/d"
        formatter.timeZone = timeZone
        sections.append(.init(
            title: "本周收支",
            lines: [
                "收入 ¥\(fmt(thisWeek.incomeMinor)) · 支出 ¥\(fmt(thisWeek.expenseMinor)) · 结余 ¥\(fmt(thisWeek.netMinor))",
                "上周结余 ¥\(fmt(lastWeek.netMinor))",
            ]
        ))

        // ② 变化（环比，只在值得说时说——Interesting ≠ Important）
        var changeLines: [String] = []
        if lastWeek.expenseMinor > 0 {
            let deltaPercent = Double(thisWeek.expenseMinor - lastWeek.expenseMinor) / Double(lastWeek.expenseMinor) * 100
            if abs(deltaPercent) >= 15 {
                let direction = deltaPercent > 0 ? "多花" : "省下"
                changeLines.append("支出比上周\(direction) ¥\(fmt(abs(thisWeek.expenseMinor - lastWeek.expenseMinor)))（\(String(format: "%.0f", abs(deltaPercent)))%）")
            }
        }
        if changeLines.isEmpty { changeLines.append("支出与上周基本持平") }
        sections.append(.init(title: "变化", lines: changeLines))

        // ③ 目标进度
        var goalLines: [String] = []
        for goal in goals {
            let progress = GoalEngine.progress(goal: goal, transactions: transactions, reference: reference)
            switch progress.status {
            case .insufficientData:
                goalLines.append("「\(goal.name)」刚起步，还看不出节奏")
            case .achieved:
                goalLines.append("🎉「\(goal.name)」已达成")
            default:
                goalLines.append("「\(goal.name)」进度 \(String(format: "%.0f", progress.percent))%，状态 \(paceLabel(progress.status))")
            }
        }
        if !goalLines.isEmpty { sections.append(.init(title: "目标", lines: goalLines)) }

        // ④ 下周预告（订阅/固定支出 7 天内到期）
        var upcoming: [String] = []
        for series in recurring {
            let days = Int(series.nextExpectedAt.timeIntervalSince(reference) / 86_400)
            if days >= 0 && days <= 7 {
                upcoming.append("¥\(fmt(series.medianAmountMinor)) 的\(series.kind == .subscription ? "订阅" : "固定支出")预计 \(days == 0 ? "今天" : "\(days) 天后")扣费")
            }
        }
        sections.append(.init(title: "下周预告", lines: upcoming.isEmpty ? ["没有已知的固定扣费"] : upcoming))

        let label = "\(formatter.string(from: current.start)) – \(formatter.string(from: reference))"
        let quiet = thisWeek.expenseMinor == 0 && goals.isEmpty && recurring.isEmpty
        return WeeklyReview(weekLabel: label, sections: sections, isAllClear: quiet)
    }

    static func paceLabel(_ status: GoalPaceStatus) -> String {
        switch status {
        case .onTrack: return "正常"
        case .atRisk: return "有风险"
        case .offTrack: return "落后"
        case .achieved: return "已达成"
        case .insufficientData: return "观察中"
        }
    }

    static func fmt(_ v: Int64) -> String {
        let amount = Double(v) / 100
        if amount == amount.rounded() { return String(format: "%.0f", amount) }
        return String(format: "%.2f", amount)
    }
}
