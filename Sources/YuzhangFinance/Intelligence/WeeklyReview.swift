import Foundation
import YuzhangDomain
import YuzhangShared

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
    /// **已验证账本视图**入口（发布路径首选）：账户/交易/事件同源且完整性干净。
    ///
    /// 周报里有真金额（本周收支、环比、下周预告），所以和情景/时间线一样，
    /// 必须走这个入口——没有干净视图就别给周报，而不是拿残缺数据算一份错的。
    public static func weekly(
        view: VerifiedLedgerView,
        goals: [GoalDefinition],
        recurring: [RecurringSeries],
        reference: Date,
        currency: CurrencyCode,
        timeZone: TimeZone
    ) -> WeeklyReview {
        weekly(
            transactions: view.transactions, goals: goals, recurring: recurring,
            reference: reference, currency: currency, timeZone: timeZone
        )
    }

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
                "收入 \(money(thisWeek.incomeMinor)) · 支出 \(money(thisWeek.expenseMinor)) · 结余 \(money(thisWeek.netMinor))",
                "上周结余 \(money(lastWeek.netMinor))",
            ]
        ))

        // ② 变化（环比，只在值得说时说——Interesting ≠ Important）
        var changeLines: [String] = []
        if lastWeek.expenseMinor > 0 {
            let deltaPercent = Double(thisWeek.expenseMinor - lastWeek.expenseMinor) / Double(lastWeek.expenseMinor) * 100
            if abs(deltaPercent) >= 15 {
                let direction = deltaPercent > 0 ? "多花" : "省下"
                changeLines.append("支出比上周\(direction) \(money(abs(thisWeek.expenseMinor - lastWeek.expenseMinor)))（\(String(format: "%.0f", abs(deltaPercent)))%）")
            }
        }
        if changeLines.isEmpty {
            // 上周**根本没有支出数据**时不能说"基本持平"——那是拿一个不存在的基线做比较。
            // 新用户（或上周没记账）会看到这句话，属于"编出来的结论"。
            changeLines.append(lastWeek.expenseMinor > 0
                ? "支出与上周基本持平"
                : "上周没有支出记录，暂时无法比较")
        }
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
            let days = dayGap(from: reference, to: series.nextExpectedAt)
            if days >= 0 && days <= 7 {
                upcoming.append("\(money(series.medianAmountMinor)) 的\(series.kind == .subscription ? "订阅" : "固定支出")预计 \(days == 0 ? "今天" : "\(days) 天后")扣费")
            }
        }
        sections.append(.init(title: "下周预告", lines: upcoming.isEmpty ? ["没有已知的固定扣费"] : upcoming))

        let label = "\(formatter.string(from: current.start)) – \(formatter.string(from: reference))"
        // "一切正常"的含义是"这周没什么可说的"：只有收入的一周（比如发薪那周）也算有事可说，
        // 不该被判定为无事。
        let quiet = thisWeek.expenseMinor == 0 && thisWeek.incomeMinor == 0
            && goals.isEmpty && recurring.isEmpty
        return WeeklyReview(weekLabel: label, sections: sections, isAllClear: quiet)
    }

    static func paceLabel(_ status: GoalPaceStatus) -> String {
        switch status {
        case .onTrack: return "正常"
        case .atRisk: return "有风险"
        case .offTrack: return "落后"
        case .achieved: return "已达成"
        case .insufficientData: return "观察中"
        case .overdue: return "已过期"
        }
    }

}
