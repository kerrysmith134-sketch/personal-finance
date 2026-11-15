import Foundation
import YuzhangDomain
import YuzhangShared

// 每日洞察的**事实包**（INV-02：AI 只消费确定性引擎算出的数字）。
//
// 为什么要单独一层：让模型"自由发挥"必然出现"这个月你花得有点多"这类空话，
// 以及编造的具体金额。事实包把可说的东西**收敛成编号条目**，模型只能选一条并解释，
// 数字必须逐字来自这里（`NumericFirewall` 事后校验）。
// 这一层是纯函数、无 IO、可单测——AI 质量的高低不再取决于提示词运气。

/// 一条可被引用的事实（编号 + 已渲染好的中文句子）。
public struct InsightFact: Hashable, Sendable {
    public let id: String
    public let text: String

    public init(id: String, text: String) {
        self.id = id
        self.text = text
    }
}

public struct InsightFacts: Hashable, Sendable {
    public let facts: [InsightFact]

    public init(facts: [InsightFact]) {
        self.facts = facts
    }

    public var isEmpty: Bool { facts.isEmpty }

    /// 给模型的正文：一行一条，编号可被引用为证据。
    public func rendered() -> String {
        facts.map { "\($0.id) \($0.text)" }.joined(separator: "\n")
    }

    public func fact(id: String) -> InsightFact? {
        facts.first { $0.id == id }
    }
}

public enum InsightFactBuilder {
    /// 事实上限：太多会让模型挑花眼、也让提示词变贵。8 条足够覆盖"最值得说的那件事"。
    public static let maxFacts = 8

    /// 构建事实包。
    ///
    /// 只放**本机算得出、可复核**的量：本月至今支出与基线对比、分类构成、预测分位、
    /// 目标进度、订阅负担、本周最大一笔。不放"感觉""应该"。
    public static func build(
        transactions: [Transaction],
        categories: [CategoryRecord],
        goals: [GoalDefinition],
        recurring: [RecurringSeries],
        forecast: ExpenseForecast?,
        current: DateInterval,
        baseline: DateInterval,
        currency: CurrencyCode = .cny,
        reference: Date = Date(),
        timeZone: TimeZone = .current,
        /// 区间的人话说法（首页传「本月至今」；测试/其它周期传中性词）。
        /// 硬编码「本月」会在非月度区间上说错话——那是文案撒谎，不是小瑕疵。
        periodLabel: String = "近期",
        calendar: Calendar = .current
    ) -> InsightFacts {
        var facts: [InsightFact] = []

        // 金额一律走模块内唯一的 `money(_:)`（AnswerMoney.swift）：
        // 再写一份同名 helper 会让"重��� ¥"这类错误没人发现（有测试守着）。

        // S1 本月至今 vs 基线
        if let comparison = SpendingEngine.compareWithBaseline(
            transactions: transactions, current: current, baseline: baseline, currency: currency
        ) {
            let sign = comparison.deltaPercent >= 0 ? "+" : ""
            facts.append(InsightFact(
                id: "S1",
                text: "\(periodLabel)（\(comparison.currentDays) 天）支出 \(money(comparison.currentMinor))，"
                    + "基线（\(comparison.baselineDays) 天）\(money(comparison.baselineMinor))，"
                    + "差额 \(sign)\(String(format: "%.0f", comparison.deltaPercent))%"
                    + "（\(money(comparison.deltaMinor))）"
            ))
        }

        // S2 分类构成（本月至今）
        let byCategory = SpendingEngine.byCategory(
            transactions: transactions, categories: categories, period: current, currency: currency
        )
        let monthTotal = byCategory.reduce(Int64(0)) { $0 + $1.totalMinor }
        if monthTotal > 0 {
            let parts = byCategory.prefix(3).map { slice in
                "\(slice.categoryName) \(money(slice.totalMinor))"
                    + "（\(String(format: "%.0f", Double(slice.totalMinor) / Double(monthTotal) * 100))%）"
            }
            facts.append(InsightFact(
                id: "S2",
                text: "本月支出构成前三：" + parts.joined(separator: "、")
            ))
        }

        // S3 预测
        if let forecast {
            facts.append(InsightFact(
                id: "S3",
                text: "按近 \(forecast.basedOnDays) 天速度，未来 \(forecast.days) 天预计支出 "
                    + "\(money(forecast.p50Minor))（区间 \(money(forecast.p10Minor)) ~ \(money(forecast.p90Minor))）"
            ))
        }

        // S4 目标（最多两个，落后优先）
        let progresses = goals
            .map { GoalEngine.progress(goal: $0, transactions: transactions, reference: reference) }
            .sorted { lhs, rhs in
                func weight(_ status: GoalPaceStatus) -> Int {
                    switch status {
                    case .overdue: return 0
                    case .offTrack: return 1
                    case .atRisk: return 2
                    case .onTrack: return 3
                    case .achieved: return 4
                    case .insufficientData: return 5
                    }
                }
                return weight(lhs.status) < weight(rhs.status)
            }
        for progress in progresses.prefix(2) {
            facts.append(InsightFact(
                id: "S4",
                text: "目标「\(progress.goal.name)」已存 \(money(progress.savedMinor)) / "
                    + "\(money(progress.goal.targetMinor))（\(String(format: "%.0f", progress.percent))%），"
                    + "状态 \(statusLabel(progress.status))"
            ))
        }

        // S5 订阅/固定支出负担
        let subscriptions = recurring.filter { $0.kind == .subscription }
        if !subscriptions.isEmpty {
            let monthly = subscriptions.reduce(Double(0)) { sum, series in
                sum + Double(series.medianAmountMinor) * 30.0 / Double(max(1, series.intervalDays))
            }
            let next = subscriptions.min { $0.nextExpectedAt < $1.nextExpectedAt }
            var text = "订阅 \(subscriptions.count) 项，合计每月约 \(money(SafeInt64.convertingSaturating(monthly.rounded())))"
            if let next {
                text += "；最近一项 \(money(next.medianAmountMinor)) 在 "
                    + DateText.monthDay(next.nextExpectedAt, timeZone: timeZone) + " 扣款"
            }
            facts.append(InsightFact(id: "S5", text: text))
        }

        // S6 本周最大一笔（用户最容易"想起"的锚点）
        let weekStart = calendar.date(byAdding: .day, value: -7, to: reference) ?? reference
        let weekLargest = transactions
            .filter { $0.countsTowardTotals && $0.type == .expense
                && $0.occurredAt >= weekStart && $0.occurredAt <= reference }
            .max { $0.amount.minorUnits < $1.amount.minorUnits }
        if let weekLargest {
            facts.append(InsightFact(
                id: "S6",
                text: "近 7 天最大一笔 \(money(weekLargest.amount.minorUnits))"
                    + (weekLargest.note.map { "（\($0)）" } ?? "")
            ))
        }

        // S7 数据充分度：让模型知道"能不能下结论"
        let recordedDays = Set(transactions.filter(\.countsTowardTotals).map {
            calendar.startOfDay(for: $0.occurredAt)
        }).count
        facts.append(InsightFact(
            id: "S7",
            text: "账本覆盖 \(recordedDays) 天" + (recordedDays < 14 ? "（样本偏少，结论要谨慎）" : "")
        ))

        return InsightFacts(facts: Array(facts.prefix(maxFacts)))
    }

    static func statusLabel(_ status: GoalPaceStatus) -> String {
        switch status {
        case .onTrack: return "按计划"
        case .atRisk: return "有落后风险"
        case .offTrack: return "落后"
        case .achieved: return "已达成"
        case .overdue: return "已逾期未达成"
        case .insufficientData: return "数据不足"
        }
    }
}
