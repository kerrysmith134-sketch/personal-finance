import Foundation
import YuzhangDomain
import YuzhangShared

// Ask 语账 v0（docs/05 §3 Golden Path「Understand」）：
// 先计算再解释 —— 禁止 User→LLM→看一堆交易→“我觉得你花多了”。
// v0 全部由确定性引擎作答；LLM 解释层 Phase 3b 叠加。
// 「没有异常/一切正常」是合法且高质量的答案。

public enum AskIntent: String, Sendable {
    case whySpendingMore      // 为什么花这么多
    case howMuchSpent         // 花了多少
    case howMuchIncome        // 收入多少
    case netFlow              // 结余
    /// 「我还能花多少」——用户问得最多的一句。此前没有这个意图，会被「花」字
    /// 带偏去回答"本月花了多少"：数字对、问题不对，用户会觉得没听懂。
    case safeToSpend
    /// 纯计算类问题（"房贷 100 万 30 年 4.1% 每月还多少"）。
    /// 单独一个意图而不是并进 `unknown`：它的证据是**计算口径本身**，
    /// 与用户账本无关——混在 `unknown` 里会让证据链塞进 8 笔交易当"证据"（假证据比没证据更糟）。
    case debtCalculation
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
    /// 首页那张「可放心使用」卡上的数字，**原样透传**。
    ///
    /// 为什么要传进来而不是在 Ask 里另算一遍：同一件事两处各算一遍，迟早会因为
    /// 口径微小差异而对不上（本项目已经栽过两次）。Ask 回答必须与用户看到的卡片一致。
    public let safeToSpendMinor: Int64?

    public init(
        transactions: [Transaction], categories: [CategoryRecord],
        currency: CurrencyCode, timeZone: TimeZone = .current,
        safeToSpendMinor: Int64? = nil
    ) {
        self.transactions = transactions
        self.categories = categories
        self.currency = currency
        self.timeZone = timeZone
        self.safeToSpendMinor = safeToSpendMinor
    }
}

public enum AskEngine {
    /// 贷款/债务问题的确定性回答（离线可用；云端可用时由 Agent 调 calculate_debt 工具）。
    /// 原则：参数不全就明说缺什么，绝不用假设值算出一个数字。
    public static func debtAnswer(question: String) -> FinancialAnswer? {
        guard let parsed = DebtEngine.parseLoanQuestion(question) else { return nil }
        let isPrepayment = parsed.prepayMinor != nil
        let principal = parsed.principalMinor
        let months = parsed.months
        let rate = parsed.annualRatePercent

        // 参数不全：说清楚缺什么（而不是猜一个利率算出漂亮数字）
        var missing: [String] = []
        // 本金在任何情况下都必需：月供算不出、提前还款节省也依赖原贷款规模。
        // （原实现在提前还款时不要求本金，随后却在 guard 里用 nil 直接返回——自相矛盾，
        //   真实问题「房贷 100 万 30 年 4.1% 提前还 10 万」恰好命中这个洞。）
        if principal == nil { missing.append("原贷款金额（如「100 万」）") }
        if months == nil { missing.append("期限（如「30 年」）") }
        if rate == nil { missing.append("年利率（如「4.1%」）") }
        if !missing.isEmpty {
            return FinancialAnswer(
                intent: .debtCalculation,
                headline: "还需要你补一个信息：\(missing.joined(separator: "、"))。可以这样说「房贷 100 万 30 年 4.1%」。",
                keyMetrics: [], evidence: [], calculations: [],
                caveats: ["按揭计算依赖利率与期限，缺一项就无法给出可信数字。"]
            )
        }
        guard let principalMinor = principal, let termMonths = months, let annualRate = rate else { return nil }

        guard let plan = DebtEngine.amortize(
            principalMinor: principalMinor, annualRatePercent: annualRate, months: termMonths
        ) else { return nil }

        let evidence = [
            "本金 ¥\(yuan(principalMinor)) · 期限 \(termMonths / 12) 年 · 年利率 \(String(format: "%.2f", annualRate))%",
            "等额本息逐期摊销（本金 + 利息）",
        ]
        let calculations = [
            "月供 = P × r × (1+r)^n / ((1+r)^n − 1)，r = 年利率 ÷ 12",
            "总利息 = 逐期利息之和 = ¥\(yuan(plan.totalInterestMinor))",
        ]

        if isPrepayment, let prepay = parsed.prepayMinor {
            // 提前还款：需要原贷款参数。按「第 12 个月末提前还」估算（并如实写进说明）——
            // 用户没说时间点时，用最常见的"满一年后提前还"作为口径，而不是拒绝回答。
            guard let outcome = DebtEngine.prepayment(
                principalMinor: principalMinor, annualRatePercent: annualRate,
                months: termMonths, prepayMinor: prepay, atMonth: min(12, termMonths - 1)
            ) else { return nil }
            return FinancialAnswer(
                intent: .debtCalculation,
                headline: "提前还 ¥\(yuan(prepay)) 可省利息约 ¥\(yuan(outcome.interestSavedMinor))，并缩短约 \(outcome.monthsSaved) 个月（月供不变）。",
                keyMetrics: [
                    AskMetric(label: "节省利息", valueMinor: outcome.interestSavedMinor, currency: .cny),
                    AskMetric(label: "原总利息", valueMinor: outcome.baseline.totalInterestMinor, currency: .cny),
                ],
                evidence: [
                    "原贷款：本金 ¥\(yuan(principalMinor)) · \(termMonths / 12) 年 · \(String(format: "%.2f", annualRate))%",
                    "提前还款 ¥\(yuan(prepay))，月供保持不变（¥\(yuan(outcome.baseline.monthlyPaymentMinor))）",
                ],
                calculations: [
                    "提前还款后按期摊销至结清：剩余期数 \(outcome.afterPrepayment.months) 期（原 \(outcome.baseline.months) 期）",
                ],
                caveats: ["按「第 12 个月末提前还、月供不变」估算；实际以银行为准，不构成贷款建议。"]
            )
        }

        return FinancialAnswer(
            intent: .unknown,
            headline: "月供约 ¥\(yuan(plan.monthlyPaymentMinor))，30 年总利息约 ¥\(yuan(plan.totalInterestMinor))（本息合计 ¥\(yuan(plan.totalPaidMinor))）。",
            keyMetrics: [
                AskMetric(label: "月供", valueMinor: plan.monthlyPaymentMinor, currency: .cny),
                AskMetric(label: "总利息", valueMinor: plan.totalInterestMinor, currency: .cny),
            ],
            evidence: evidence,
            calculations: calculations,
            caveats: ["按等额本息估算，未含手续费/保险/提前还款条款；不构成贷款建议。"]
        )
    }

    static func yuan(_ minorUnits: Int64) -> String {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        formatter.groupingSeparator = ","
        return formatter.string(from: NSNumber(value: Double(minorUnits) / 100)) ?? "0"
    }

    // MARK: - 意图路由（关键词规则，AskIntent 无云端依赖）    // MARK: - 意图路由（关键词规则，AskIntent 无云端依赖）

    public static func route(_ question: String) -> AskIntent {
        let q = question.lowercased()
        // 「为什么…这么多」中间常夹着主语（"怎么**这个月**花这么多"）——
        // 原来要求"为什么"和"这么多"紧挨着，于是只落到普通支出问法上，答非所问。
        let asksWhy = q.contains("为什么") || q.contains("咋") || q.contains("怎么")
        let asksTooMuch = q.contains("这么多") || q.contains("多钱") || q.contains("花多")
        if asksWhy && asksTooMuch { return .whySpendingMore }
        if q.contains("花多了") || q.contains("花超了") || q.contains("花超支") { return .whySpendingMore }
        // 「还能花」必须在「花」之前判定，否则永远被通用支出问法抢走
        if q.contains("还能花") || q.contains("能花多少") || q.contains("放心花")
            || q.contains("可以花多少") || q.contains("能不能花") { return .safeToSpend }
        // 收进口语说法写全：进账/入账/挣 都表示"钱进来"（压力语料扫出「进账多少」漏了）
        // 「和上月比怎么样」「哪个分类涨得最多」这类问题，答案就是为什么-花的对比与分类贡献
        // （whySpendingMore 同时给出基线对比与贡献榜）。此前未收录，导致这些问法落到 unknown。
        if q.contains("比上月") || q.contains("和上月比") || q.contains("涨得最多") || q.contains("涨最多")
            || q.contains("哪个分类") || q.contains("花得最多") {
            return .whySpendingMore
        }
        if q.contains("收入") || q.contains("赚") || q.contains("挣")
            || q.contains("进账") || q.contains("入账") || q.contains("到账") { return .howMuchIncome }
        if q.contains("结余") || q.contains("剩") || q.contains("存") { return .netFlow }
        if q.contains("花") || q.contains("支出") || q.contains("消费") { return .howMuchSpent }
        return .unknown
    }

    /// 「还能花多少」：**原样复述首页那张卡的数字**，并说清它随记账更新。
    /// 拿不到数字时如实说拿不到，绝不临时拍一个（禁假精确）。
    static func safeToSpendAnswer(context: AskContext) -> FinancialAnswer {
        guard let value = context.safeToSpendMinor else {
            return FinancialAnswer(
                intent: .safeToSpend,
                headline: "暂时估算不出来——需要更多记账数据，或者还没设置现金底线。",
                keyMetrics: [],
                evidence: [],
                calculations: ["SafeToSpendEngine：数据不足时不给数字（禁假精确）"],
                caveats: ["可以先记几笔账，或在「我的 · 安全底线」里设置现金缓冲"]
            )
        }
        return FinancialAnswer(
            intent: .safeToSpend,
            headline: "本月还能放心花约 \(money(value))。",
            keyMetrics: [AskMetric(label: "本月还能放心花", valueMinor: value, currency: context.currency)],
            evidence: ["与首页「可放心使用」卡上的数字一致（同一处计算，不重复算）"],
            calculations: ["用你设置的最低现金底线，从可用现金里扣掉月底前的预估支出"],
            caveats: ["会随每天的记账与月底临近而更新"]
        )
    }

    /// 近似金额（整数元）：用于**折算/估计**出来的数字，避免假精确。
    static func approxMinor(_ minor: Int64) -> String {
        let yuan = (Double(minor) / 100).rounded()
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 0
        return formatter.string(from: NSNumber(value: yuan)) ?? String(format: "%.0f", yuan)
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
        case .debtCalculation:
            // 走到这里说明没解析出金额（有金额的贷款问题由 debtAnswer 直接答）
            return unknownAnswer(intent)
        case .safeToSpend:
            return safeToSpendAnswer(context: context)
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
                headline: "本月收入 \(money(flow.incomeMinor))。",
                keyMetrics: [AskMetric(label: "本月收入", valueMinor: flow.incomeMinor, currency: context.currency)],
                evidence: ["区间：\(DateText.monthDay(monthStart, timeZone: context.timeZone)) 起"],
                calculations: ["统计本月所有收入", "转账不算收入；退款只冲减支出、不算收入"],
                caveats: []
            )
        case .safeToSpend:
            // 已在 answer() 里前置处理；这里兜住 switch 穷尽性（不会被走到）
            return safeToSpendAnswer(context: context)
        case .netFlow:
            return FinancialAnswer(
                intent: intent,
                headline: "本月结余 \(money(flow.netMinor))（收入 \(money(flow.incomeMinor)) − 支出 \(money(flow.expenseMinor))）。",
                keyMetrics: [
                    AskMetric(label: "结余", valueMinor: flow.netMinor, currency: context.currency),
                    AskMetric(label: "收入", valueMinor: flow.incomeMinor, currency: context.currency),
                    AskMetric(label: "支出", valueMinor: flow.expenseMinor, currency: context.currency),
                ],
                evidence: [],
                calculations: ["结余 = 本月收入 − 本月支出", "转账不进不出，不影响结余"],
                caveats: []
            )
        case .howMuchSpent:
            let slices = SpendingEngine.byCategory(
                transactions: context.transactions, categories: context.categories,
                period: period, currency: context.currency
            )
            let top = slices.prefix(3).map { "\($0.categoryName) \(money($0.totalMinor))" }
            return FinancialAnswer(
                intent: intent,
                headline: "本月已支出 \(money(flow.expenseMinor))" + (top.isEmpty ? "。" : "，主要在：" + top.joined(separator: "、") + "。"),
                keyMetrics: [AskMetric(label: "本月支出", valueMinor: flow.expenseMinor, currency: context.currency)],
                evidence: top.map { "分类：\($0)" },
                calculations: ["按分类汇总本月支出，退款会冲减对应分类"],
                caveats: []
            )
        case .whySpendingMore, .debtCalculation, .unknown:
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
            // 贡献值是**按天数折算出来的估计**，给到分是假精确（项目红线：禁假精确）。
            // 统一按整数元呈现，与"约"的语义一致。
            let top = contributions.prefix(3).map {
                "\($0.categoryName) 约 ¥\(approxMinor($0.deltaMinor))（贡献 \(String(format: "%.0f", $0.sharePercent))%）"
            }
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
            evidence: contributions.map { "\($0.categoryName)：+\(money($0.deltaMinor))，贡献 \(String(format: "%.0f", $0.sharePercent))%" },
            calculations: [
                "当前区间 \(comparison.currentDays) 天 × 支出 \(money(comparison.currentMinor))",
                "基线区间 \(comparison.baselineDays) 天 × 支出 \(money(comparison.baselineMinor))",
                "过去 3 个月的日均支出作为基线，再按本月实际天数折算后对比（避免拿不完整的月份与整月直接相减）",
            ],
            caveats: ["这是相关性归因（哪类支出贡献了增量），不构成因果判断"]
        )
    }

    private static func unknownAnswer(_ intent: AskIntent) -> FinancialAnswer {
        FinancialAnswer(
            intent: intent,
            headline: "账本里还没有能直接回答这个问题的口径。可以换个问法试试：「这个月花了多少」「和上月比怎么样」「能不能买 ¥3,000 的电脑」「房贷 100 万 30 年 4.1% 每月还多少」；开启云端 AI 后，也可以直接问开放问题。",
            keyMetrics: [], evidence: [], calculations: [], caveats: []
        )
    }

}
