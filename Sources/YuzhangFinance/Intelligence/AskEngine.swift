import Foundation
import YuzhangDomain

// Ask 语帐 v0（docs/05 §3 Golden Path「Understand」）：
// 先计算再解释 —— 禁止 User→LLM→看一堆交易→“我觉得你花多了”。
// v0 全部由确定性引擎作答；LLM 解释层 Phase 3b 叠加。
// 「没有异常/一切正常」是合法且高质量的答案。

public enum AskIntent: String, Sendable {
    case whySpendingMore      // 为什么花这么多
    case howMuchSpent         // 花了多少
    case howMuchIncome        // 收入多少
    case netFlow              // 结余
    case unknown
}

public struct AskMetric: Hashable, Sendable {
    public let label: String
    public let valueMinor: Int64
    public let currency: CurrencyCode
    public init(label: String, valueMinor: Int64, currency: CurrencyCode) {
        self.label = label
        self.valueMinor = valueMinor
        self.currency = currency
    }
}

public struct FinancialAnswer: Hashable, Sendable {
    public let intent: AskIntent
    public let headline: String
    public let keyMetrics: [AskMetric]
    /// 证据：分类贡献、对比区间等（UI 可展开「为什么」，INV-16）。
    public let evidence: [String]
    /// 计算过程（口径与折算方式，可解释性）。
    public let calculations: [String]
    public let caveats: [String]

    public init(
        intent: AskIntent, headline: String, keyMetrics: [AskMetric],
        evidence: [String], calculations: [String], caveats: [String]
    ) {
        self.intent = intent
        self.headline = headline
        self.keyMetrics = keyMetrics
        self.evidence = evidence
        self.calculations = calculations
        self.caveats = caveats
    }
}

public struct AskContext: Sendable {
    public let transactions: [Transaction]
    public let categories: [CategoryRecord]
    public let currency: CurrencyCode
    public let timeZone: TimeZone

    public init(
        transactions: [Transaction], categories: [CategoryRecord],
        currency: CurrencyCode, timeZone: TimeZone = .current
    ) {
        self.transactions = transactions
        self.categories = categories
        self.currency = currency
        self.timeZone = timeZone
    }
}

public enum AskEngine {
    // MARK: - 意图路由（关键词规则，AskIntent 无云端依赖）

    public static func route(_ question: String) -> AskIntent {
        let q = question.lowercased()
        if q.contains("为什么") || q.contains("咋这么多") || q.contains("怎么这么多") || q.contains("花多了") { return .whySpendingMore }
        if q.contains("收入") || q.contains("赚") || q.contains("到账多少") { return .howMuchIncome }
        if q.contains("结余") || q.contains("剩") || q.contains("存") { return .netFlow }
        if q.contains("花") || q.contains("支出") || q.contains("消费") { return .howMuchSpent }
        return .unknown
    }

    // MARK: - 作答

    public static func answer(
        _ question: String,
        context: AskContext,
        reference: Date,
        calendar: Calendar = .current
    ) -> FinancialAnswer {
        let intent = route(question)
        switch intent {
        case .whySpendingMore:
            return whySpendingMore(context: context, reference: reference, calendar: calendar)
        case .howMuchSpent, .howMuchIncome, .netFlow, .unknown:
            return periodSummary(intent: intent, context: context, reference: reference, calendar: calendar)
        }
    }

    // MARK: 本月/区间汇总

    private static func periodSummary(
        intent: AskIntent,
        context: AskContext,
        reference: Date,
        calendar: Calendar
    ) -> FinancialAnswer {
        var cal = calendar
        cal.timeZone = context.timeZone
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: reference)) ?? reference
        let period = DateInterval(start: monthStart, duration: reference.timeIntervalSince(monthStart) + 1)
        let flow = CashflowEngine.cashflow(transactions: context.transactions, period: period, currency: context.currency)

        switch intent {
        case .howMuchIncome:
            return FinancialAnswer(
                intent: intent,
                headline: "本月收入 ¥\(minor(flow.incomeMinor))。",
                keyMetrics: [AskMetric(label: "本月收入", valueMinor: flow.incomeMinor, currency: context.currency)],
                evidence: ["区间：\(monthStart) 起"],
                calculations: ["CashflowEngine.cashflow(本月)", "统计 income 类型，转账与退款不计入"],
                caveats: []
            )
        case .netFlow:
            return FinancialAnswer(
                intent: intent,
                headline: "本月结余 ¥\(minor(flow.netMinor))（收入 ¥\(minor(flow.incomeMinor)) − 支出 ¥\(minor(flow.expenseMinor))）。",
                keyMetrics: [
                    AskMetric(label: "结余", valueMinor: flow.netMinor, currency: context.currency),
                    AskMetric(label: "收入", valueMinor: flow.incomeMinor, currency: context.currency),
                    AskMetric(label: "支出", valueMinor: flow.expenseMinor, currency: context.currency),
                ],
                evidence: [],
                calculations: ["net = income − expense；转账不影响"],
                caveats: []
            )
        case .howMuchSpent:
            let slices = SpendingEngine.byCategory(
                transactions: context.transactions, categories: context.categories,
                period: period, currency: context.currency
            )
            let top = slices.prefix(3).map { "\($0.categoryName) ¥\(minor($0.totalMinor))" }
            return FinancialAnswer(
                intent: intent,
                headline: "本月已支出 ¥\(minor(flow.expenseMinor))" + (top.isEmpty ? "。" : "，主要在：" + top.joined(separator: "、") + "。"),
                keyMetrics: [AskMetric(label: "本月支出", valueMinor: flow.expenseMinor, currency: context.currency)],
                evidence: top.map { "分类：\($0)" },
                calculations: ["SpendingEngine.byCategory(本月)"],
                caveats: []
            )
        case .whySpendingMore, .unknown:
            return unknownAnswer(intent)
        }
    }

    // MARK: 为什么花这么多（基线 + 贡献度 + 一次性剔除提示）

    private static func whySpendingMore(
        context: AskContext,
        reference: Date,
        calendar: Calendar
    ) -> FinancialAnswer {
        var cal = calendar
        cal.timeZone = context.timeZone
        let monthStart = cal.date(from: cal.dateComponents([.year, .month], from: reference)) ?? reference
        let current = DateInterval(start: monthStart, duration: reference.timeIntervalSince(monthStart) + 1)
        let baselineStart = cal.date(byAdding: .month, value: -3, to: monthStart) ?? monthStart
        let baseline = DateInterval(start: baselineStart, duration: current.start.timeIntervalSince(baselineStart))

        guard let comparison = SpendingEngine.compareWithBaseline(
            transactions: context.transactions, current: current, baseline: baseline, currency: context.currency
        ) else {
            return FinancialAnswer(
                intent: .whySpendingMore,
                headline: "数据还不够，暂时无法可靠对比。再记几天账我就能回答这个问题。",
                keyMetrics: [], evidence: [], 
                calculations: ["基线需要过去 3 个完整可比周期的支出数据"],
                caveats: ["数据充分性 D1：不足以支撑归因（诚实优于猜测）"]
            )
        }

        let contributions = SpendingEngine.contribution(
            transactions: context.transactions, categories: context.categories,
            current: current, baseline: baseline, currency: context.currency
        )
        let sign = comparison.deltaMinor >= 0 ? "高" : "低"
        var headline = "按日均折算，本月支出比过去三个月平均\(sign) \(String(format: "%.0f", abs(comparison.deltaPercent)))%。"
        if contributions.isEmpty {
            headline += "没有发现单一类别贡献明显增量，属于正常波动。"
        } else {
            let top = contributions.prefix(3).map { "\($0.categoryName) +¥\(minor($0.deltaMinor))（贡献 \(String(format: "%.0f", $0.sharePercent))%）" }
            headline += "主要来自：" + top.joined(separator: "、") + "。"
        }

        return FinancialAnswer(
            intent: .whySpendingMore,
            headline: headline,
            keyMetrics: [
                AskMetric(label: "本月至今支出", valueMinor: comparison.currentMinor, currency: context.currency),
                AskMetric(label: "过去三月平均（折算）", valueMinor: comparison.baselineMinor, currency: context.currency),
                AskMetric(label: "折算差值", valueMinor: comparison.deltaMinor, currency: context.currency),
            ],
            evidence: contributions.map { "\($0.categoryName)：+¥\(minor($0.deltaMinor))，贡献 \(String(format: "%.0f", $0.sharePercent))%" },
            calculations: [
                "当前区间 \(comparison.currentDays) 天 × 支出 ¥\(minor(comparison.currentMinor))",
                "基线区间 \(comparison.baselineDays) 天 × 支出 ¥\(minor(comparison.baselineMinor))",
                "按日均折算到基线同等天数后对比（period normalization）",
            ],
            caveats: ["这是相关性归因（哪类支出贡献了增量），不构成因果判断"]
        )
    }

    private static func unknownAnswer(_ intent: AskIntent) -> FinancialAnswer {
        FinancialAnswer(
            intent: intent,
            headline: "这个问题我还没学会。可以问我：「这个月为什么花这么多」「这个月花了多少」「结余多少」。",
            keyMetrics: [], evidence: [], calculations: [], caveats: []
        )
    }

    private static func minor(_ v: Int64) -> String {
        let amount = Double(v) / 100
        if amount == amount.rounded() {
            return String(format: "%.0f", amount)
        }
        return String(format: "%.2f", amount)
    }
}
