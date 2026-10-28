import Foundation
import YuzhangShared
import YuzhangDomain
import YuzhangFinance

// Agent 工具注册表：把确定性引擎封装成模型可调用的只读工具。
// 每个工具 = 规格里 P0 工具清单中的一项（GetCashflow/GetSpending/GetForecast/CalculateScenario…），
// 输出是 JSON（进入答案的数字唯一来源），执行零副作用（INV-03：循环内无写账本通道）。

/// Agent 工作上下文：App 一次性注入的确定性快照（都是引擎产物，不由模型提供）。
public struct AgentSnapshot: Sendable {
    /// **账本数据唯一来源**：已验证账本视图（账户/交易/分类/事件同源 + 完整性干净）。
    ///
    /// 修前这里还存着裸 `transactions/accounts/categories`，与视图并存 ——
    /// "工具作者随手用裸数据"就绕过了 C-45 的类型约束。现在裸字段被删掉，
    /// 三个数据属性都从视图派生；视图为 nil 时工具必须回答"数据不完整"，而不是给 0。
    public var verifiedView: VerifiedLedgerView?
    public var transactions: [Transaction] { verifiedView?.transactions ?? [] }
    public var categories: [CategoryRecord] { verifiedView?.categories ?? [] }
    public var accounts: [Account] { verifiedView?.accounts ?? [] }

    public var goals: [(goal: GoalDefinition, progress: GoalProgress)]
    public var recurring: [RecurringSeries]
    public var incomeModel: IncomeModel?
    public var forecast: ExpenseForecast?
    public var profile: PersonalProfile?
    public var sheet: BalanceSheet?
    public var timeline: CashFlowTimeline?
    public var bufferMinor: Int64?
    /// 分类预算状态（已算好；工具只读）
    public var budgetStatuses: [CategoryBudgetStatus] = []
    public var merchantNames: [MerchantID: String]
    public var reference: Date
    public var timeZone: TimeZone
    /// 可用现金（来自账本重放快照）。工具里的 What-if 推演必须用它，
    /// 否则 Agent 给出的"30 天后现金"与首页/Ask 是两套口径（B-19 剩余）。
    public var availableCashMinor: Int64? = nil
    /// 账本完整性：`unknown`/`degraded` 时不该发布确定性推演（B-40/B-43）。
    public var dataCompleteness: FinancialSnapshot.Completeness = .unknown
    public init(
        verifiedView: VerifiedLedgerView?,
        goals: [(goal: GoalDefinition, progress: GoalProgress)], recurring: [RecurringSeries],
        incomeModel: IncomeModel?, forecast: ExpenseForecast?, profile: PersonalProfile?,
        sheet: BalanceSheet?, timeline: CashFlowTimeline?, bufferMinor: Int64?,
        budgetStatuses: [CategoryBudgetStatus] = [],
        merchantNames: [MerchantID: String] = [:],
        reference: Date, timeZone: TimeZone,
        availableCashMinor: Int64? = nil,
        dataCompleteness: FinancialSnapshot.Completeness = .unknown
    ) {
        self.verifiedView = verifiedView
        self.goals = goals
        self.recurring = recurring
        self.incomeModel = incomeModel
        self.forecast = forecast
        self.profile = profile
        self.sheet = sheet
        self.timeline = timeline
        self.bufferMinor = bufferMinor
        self.budgetStatuses = budgetStatuses
        self.merchantNames = merchantNames
        self.reference = reference
        self.timeZone = timeZone
        self.availableCashMinor = availableCashMinor
        self.dataCompleteness = dataCompleteness
        self.verifiedView = verifiedView
    }
}

public enum AgentTools {
    /// 模型给的「元」→ 分，**带边界**。
    ///
    /// 为什么必须有：`args` 完全来自模型输出（可被提示注入操纵）。
    /// `Int64((1e30 * 100).rounded())` 在 Swift 里是 **trap 而不是抛错**，
    /// 一次注入或一次幻觉就能让 App 闪退。这里把"不合法"变成返回 nil，
    /// 由调用方走已有的 `{"error":...}` 路径——失败要能被拒绝，不能崩。
    /// 上限 1e12 元（≈1 万亿元）：远超任何个人财务场景，又离 Int64 溢出很远。
    static func minorUnits(fromYuan text: String) -> Int64? {
        // 口径统一到 `YuanConversion`（这里原本自己写了一遍保护——
        // "每处各写一遍"正是这个坑反复复发的原因）。
        YuanConversion.minorUnits(fromYuanText: text)
    }

    /// 组装注册表（顺序即给模型看的菜单顺序；每个都只读）。
    public static func registry(for snapshot: AgentSnapshot) -> [AgentTool] {
        let calendar = {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = snapshot.timeZone
            return c
        }()

        return [
            AgentTool(
                name: "get_financial_state",
                description: "当前财务状态：净值、流动性覆盖天数、负债、本月储蓄率、健康度",
                arguments: []
            ) { _ in
                guard snapshot.verifiedView != nil else {
                    return "{\"available\":false,\"reason\":\"账本数据不完整，暂不给财务状态\"}"
                }
                let savings = SavingsEngine.summary(
                    transactions: snapshot.transactions,
                    period: Self.monthInterval(reference: snapshot.reference, calendar: calendar),
                    currency: .cny
                )
                guard let sheet = snapshot.sheet else {
                    return "{\"available\":false,\"reason\":\"账本还在初始化\"}"
                }
                return """
                {"net_worth_minor":\(sheet.netWorthMinor),"liquid_minor":\(sheet.liquidAssetsMinor),\
                "liabilities_minor":\(sheet.totalLiabilitiesMinor),\
                "liquidity_days":\(sheet.liquidityDays.map(String.init) ?? "null"),\
                "month_savings_rate":\(savings.ratePercent.map { String(format: "%.0f", $0) } ?? "null"),\
                "health":"\(sheet.health.level.rawValue)"}
                """
            },

            AgentTool(
                name: "get_cashflow",
                description: "本月收入/支出/结余（周期扣费与预测请用别的工具）",
                arguments: []
            ) { _ in
                guard snapshot.verifiedView != nil else {
                    return "{\"available\":false,\"reason\":\"账本数据不完整，暂不给现金流\"}"
                }
                let flow = CashflowEngine.cashflow(
                    transactions: snapshot.transactions,
                    period: Self.monthInterval(reference: snapshot.reference, calendar: calendar),
                    currency: .cny
                )
                return """
                {"month_income_minor":\(flow.incomeMinor),"month_expense_minor":\(flow.expenseMinor),\
                "month_net_minor":\(flow.netMinor)}
                """
            },

            AgentTool(
                name: "get_spending",
                description: "支出结构：分类金额与环比、消费去向 Top 商户",
                arguments: []
            ) { _ in
                guard snapshot.verifiedView != nil else {
                    return "{\"available\":false,\"reason\":\"账本数据不完整，暂不给支出结构\"}"
                }
                let interval = Self.monthInterval(reference: snapshot.reference, calendar: calendar)
                let previous = DateInterval(
                    start: interval.start.addingTimeInterval(-interval.duration), end: interval.start
                )
                // 条数刻意收窄（8→6、5→3）：这些 JSON 会整段进 LLM 上下文，
                // 而端侧模型在 OS 26 / M1-M2 上只有 4,096 token。用户问"钱花哪了"
                // 只需要主要去向，不需要第 7、第 8 名——用窗口换答案的稳定性。
                let trends = LedgerAnalytics.categoryTrends(
                    transactions: snapshot.transactions, categories: snapshot.categories,
                    current: interval, previous: previous, currency: .cny, limit: 6
                )
                let top = LedgerAnalytics.topMerchants(
                    transactions: snapshot.transactions, merchantNames: snapshot.merchantNames,
                    period: interval, currency: .cny, limit: 3
                )
                let trendJSON = trends.map { trend in
                    let change = trend.changePercent.map { String(format: "%.0f", $0) } ?? "null"
                    return "{\"name\":\"\(trend.name)\",\"minor\":\(trend.currentMinor),\"change_percent\":\(change)}"
                }.joined(separator: ",")
                let merchantJSON = top.map { "{\"name\":\"\($0.name)\",\"minor\":\($0.amountMinor),\"count\":\($0.count)}" }
                    .joined(separator: ",")
                return "{\"categories\":[\(trendJSON)],\"top_merchants\":[\(merchantJSON)]}"
            },

            AgentTool(
                name: "get_goals",
                description: "目标列表与进度（所需月供、节奏状态）",
                arguments: []
            ) { _ in
                let json = snapshot.goals.map { entry in
                    let required = entry.progress.requiredMonthlyMinor.map(String.init) ?? "null"
                    let percent = String(format: "%.0f", entry.progress.percent)
                    return "{\"name\":\"\(entry.goal.name)\",\"target_minor\":\(entry.goal.targetMinor),\"saved_minor\":\(entry.progress.savedMinor),\"remaining_minor\":\(entry.progress.remainingMinor),\"progress_percent\":\(percent),\"required_monthly_minor\":\(required)}"
                }.joined(separator: ",")
                return "{\"goals\":[\(json)],\"count\":\(snapshot.goals.count)}"
            },

            AgentTool(
                name: "get_forecast",
                description: "本月剩余支出预测 P10/P50/P90 与预计结余",
                arguments: []
            ) { _ in
                guard snapshot.verifiedView != nil else {
                    return "{\"available\":false,\"reason\":\"账本数据不完整，暂不预测\"}"
                }
                guard let forecast = snapshot.forecast else {
                    return "{\"available\":false,\"reason\":\"记账不足一周，无法预测\"}"
                }
                let flow = CashflowEngine.cashflow(
                    transactions: snapshot.transactions,
                    period: Self.monthInterval(reference: snapshot.reference, calendar: calendar),
                    currency: .cny
                )
                return """
                {"p10_minor":\(forecast.p10Minor),"p50_minor":\(forecast.p50Minor),\
                "p90_minor":\(forecast.p90Minor),"month_income_minor":\(flow.incomeMinor)}
                """
            },

            AgentTool(
                name: "get_cash_timeline",
                description: "未来 30 天现金流推演：最低点及日期、是否会击穿安全底线",
                arguments: []
            ) { _ in
                guard let timeline = snapshot.timeline else {
                    return "{\"available\":false,\"reason\":\"暂无推演数据\"}"
                }
                return """
                {"minimum_minor":\(timeline.minimum.balanceMinor),\
                "minimum_date":"\(Self.dayString(timeline.minimum.date, calendar: calendar))",\
                "breach_date":\(timeline.breachDate.map { "\"\(Self.dayString($0, calendar: calendar))\"" } ?? "null"),\
                "end_minor":\(timeline.endBalanceMinor)}
                """
            },

            AgentTool(
                name: "get_profile",
                description: "个人财务画像：月均支出、储蓄率、周末强度、最大商户、数据充分度",
                arguments: []
            ) { _ in
                guard let profile = snapshot.profile else {
                    return "{\"available\":false,\"reason\":\"数据还在积累\"}"
                }
                return """
                {"monthly_avg_expense_minor":\(profile.monthlyAverageExpenseMinor.map(String.init) ?? "null"),\
                "savings_rate":\(profile.savingsRatePercent.map { String(format: "%.0f", $0) } ?? "null"),\
                "weekend_intensity":\(profile.weekendIntensity.map { String(format: "%.1f", $0) } ?? "null"),\
                "sufficiency":"\(profile.sufficiency)"}
                """
            },

            AgentTool(
                name: "get_budgets",
                description: "各分类预算执行情况：预算、已花、剩余、是否超支/花得偏快",
                arguments: []
            ) { _ in
                guard !snapshot.budgetStatuses.isEmpty else {
                    return "{\"available\":false,\"reason\":\"还没有设置分类预算\"}"
                }
                let json = snapshot.budgetStatuses.map { status in
                    "{\"category\":\"\(status.categoryName)\",\"budget_minor\":\(status.budgetMinor),"
                        + "\"spent_minor\":\(status.spentMinor),\"remaining_minor\":\(status.remainingMinor),"
                        + "\"pace\":\"\(status.pace.rawValue)\"}"
                }.joined(separator: ",")
                return "{\"budgets\":[\(json)]}"
            },

            AgentTool(
                name: "calculate_debt",
                description: "贷款/债务计算：月供、总利息；或提前还款可省利息。"

                    + "参数 principal_yuan（贷款本金，元）、annual_rate_percent（年利率，如 4.1）、"
                    + "months（期限，月数；30 年=360）、prepay_yuan（可选，提前还款额，元）",
                arguments: ["principal_yuan", "annual_rate_percent", "months", "prepay_yuan"]
            ) { args in
                guard let principalYuan = Double(args["principal_yuan"] ?? ""),
                      let rate = Double(args["annual_rate_percent"] ?? ""),
                      let months = Int(args["months"] ?? ""),
                      let principalMinor = Self.minorUnits(fromYuan: args["principal_yuan"] ?? ""),
                      principalYuan.isFinite else {
                    return "{\"error\":\"需要 principal_yuan / annual_rate_percent / months\"}"
                }
                guard let plan = DebtEngine.amortize(
                    principalMinor: principalMinor, annualRatePercent: rate, months: months
                ) else {
                    return "{\"error\":\"参数不合法\"}"
                }
                if let prepayYuanText = args["prepay_yuan"] {
                    guard let prepayMinor = Self.minorUnits(fromYuan: prepayYuanText) else {
                        return "{\"error\":\"提前还款参数不合法\"}"
                    }
                    guard let outcome = DebtEngine.prepayment(
                        principalMinor: principalMinor, annualRatePercent: rate,
                        months: months, prepayMinor: prepayMinor, atMonth: min(12, max(1, months - 1))
                    ) else {
                        return "{\"error\":\"提前还款参数不合法\"}"
                    }
                    return """
                    {"monthly_payment_minor":\(plan.monthlyPaymentMinor),\
                    "baseline_total_interest_minor":\(plan.totalInterestMinor),\
                    "interest_saved_minor":\(outcome.interestSavedMinor),\
                    "months_saved":\(outcome.monthsSaved),\
                    "assumption":"prepay at month 12, payment unchanged"}
                    """
                }
                return """
                {"monthly_payment_minor":\(plan.monthlyPaymentMinor),\
                "total_interest_minor":\(plan.totalInterestMinor),\
                "total_paid_minor":\(plan.totalPaidMinor),"months":\(plan.months)}
                """
            },

            AgentTool(
                name: "calculate_scenario",
                description: "What-if 推演：每月支出变化 amount_yuan 元，30 天后的现金与结余变化（只推演，不改账本）",
                arguments: ["amount_yuan（正=多花，负=少花）"]
            ) { args in
                guard let deltaMinor = Self.minorUnits(fromYuan: args["amount_yuan"] ?? ""), deltaMinor != 0 else {
                    return "{\"error\":\"需要 amount_yuan 参数\"}"
                }
                let question = ScenarioQuestion(
                    monthlyExpenseDeltaMinor: deltaMinor,
                    horizonDays: 30
                )
                // **发布门**：数据不完整时不给确定性推演（B-40/B-43）。
                let verdict = FinancialConclusionGate.verdict(for: snapshot.dataCompleteness)
                guard verdict.allowsAnyConclusion else {
                    return "{\"available\":false,\"reason\":\"账本数据不完整，暂不做推演\"}"
                }
                // 只从已验证视图推演（C-45）：没有它就不给数字。
                guard let view = snapshot.verifiedView else {
                    return "{\"available\":false,\"reason\":\"账本数据不完整，暂不做推演\"}"
                }
                let result = ScenarioEngine.simulate(
                    question: question,
                    view: view,
                    goals: snapshot.goals.map(\.goal),
                    bufferMinor: snapshot.bufferMinor ?? 0,
                    reference: snapshot.reference,
                    currency: .cny,
                    availableCashMinor: snapshot.availableCashMinor
                )
                guard let result else { return "{\"available\":false,\"reason\":\"数据不足无法推演\"}" }
                return """
                {"now_minimum_minor":\(result.baseMinimumCashMinor),"after_minimum_minor":\(result.scenarioMinimumCashMinor),\
                "now_end_minor":\(result.baseEndCashMinor),"after_end_minor":\(result.scenarioEndCashMinor),\
                "goal_days_delta":\(result.goalCompletionDeltaDays.map(String.init) ?? "null")}
                """
            },
        ]
    }

    static func monthInterval(reference: Date, calendar: Calendar) -> DateInterval {
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: reference)) ?? reference
        return DateInterval(start: monthStart, duration: reference.timeIntervalSince(monthStart))
    }

    static func dayString(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }
}
