import Foundation
import YuzhangDomain
import YuzhangShared

// DecisionEngine v0（docs/05 §3 Golden Path「Decide」，冻结规则来自 Sprint 89）：
// - 「余额够」≠「买得起」：必须过 Safe-to-Spend 门槛（可用现金 − 宪法缓冲 − 未来 30 天义务）
// - 强制 No-Action 选项（INV-13，防 Action Bias）
// - Scenario 只在计算里推演，永不写 Ledger（INV-06）
// - 看 Minimum Cash Path 而非月底余额
// - 最后一步是 Wait for User Decision，不是替用户拍板
// - 数据不足 → 诚实说不足（D 分级），不编建议

public enum DecisionDataSufficiency: String, Sendable {
    case d0None = "D0", d1Minimal = "D1", d2Limited = "D2", d3Usable = "D3", d4Strong = "D4"
}

public struct DecisionOption: Hashable, Sendable {
    public enum Verdict: String, Sendable {
        case recommended    // 推荐（含 No-Action 胜出时 No-Action 即 recommended）
        case feasible       // 可行但非最优
        case infeasible     // 违反硬约束（不可行，不是「扣分」）
        case neutral
    }

    public let label: String
    public let isNoAction: Bool
    public let verdict: Verdict
    /// 选择该选项后的最低现金路径（未来 30 天推演的最低点）。
    public let minimumCashAfterMinor: Int64?
    /// 与 No-Action 相比的机会成本/影响说明。
    public let impact: String
    /// 最低现金出现的日期（Minimum Cash Date）。
    public let minimumCashDate: Date?
    /// 若中途击穿缓冲，回到缓冲线之上的日期（Recovery Date）；未击穿或 30 天内未恢复则 nil。
    public let recoveryDate: Date?
    /// 该选项触碰的目标层级检查（O0-O9，硬门 O0-O4 失败即不可行）。
    public let objectiveChecks: [ObjectiveCheck]

    public init(
        label: String, isNoAction: Bool, verdict: DecisionOption.Verdict,
        minimumCashAfterMinor: Int64?, impact: String,
        minimumCashDate: Date? = nil, recoveryDate: Date? = nil,
        objectiveChecks: [ObjectiveCheck] = []
    ) {
        self.label = label
        self.isNoAction = isNoAction
        self.verdict = verdict
        self.minimumCashAfterMinor = minimumCashAfterMinor
        self.impact = impact
        self.minimumCashDate = minimumCashDate
        self.recoveryDate = recoveryDate
        self.objectiveChecks = objectiveChecks
    }
}

public struct DecisionAnswer: Hashable, Sendable {
    public let question: String
    public let item: String
    public let amountMinor: Int64
    public let headline: String
    public let options: [DecisionOption]   // 必含 No-Action（INV-13）
    /// What Would Change This（可解释性：差多少就能改变结论）。
    public let whatWouldChange: [String]
    public let calculations: [String]
    public let caveats: [String]
    public let sufficiency: DecisionDataSufficiency
    /// 分解置信度（规格 186990：不是单一数字，是各维度 + 最短板）。
    public let confidence: DecisionConfidence?
    /// 「现在买」选项的硬门评估结果（INV-12 的显式编码）。
    public let hardGate: ObjectiveGateResult?

    public init(
        question: String, item: String, amountMinor: Int64, headline: String,
        options: [DecisionOption], whatWouldChange: [String], calculations: [String],
        caveats: [String], sufficiency: DecisionDataSufficiency,
        confidence: DecisionConfidence? = nil, hardGate: ObjectiveGateResult? = nil
    ) {
        self.question = question
        self.item = item
        self.amountMinor = amountMinor
        self.headline = headline
        self.options = options
        self.whatWouldChange = whatWouldChange
        self.calculations = calculations
        self.caveats = caveats
        self.sufficiency = sufficiency
        self.confidence = confidence
        self.hardGate = hardGate
    }
}

public enum DecisionEngine {
    /// 是否为「能不能买/该不该」类问题（路由）。
    public static func isDecisionQuestion(_ question: String) -> Bool {
        let q = question.lowercased()
        return ["能不能买", "可以买", "该不该买", "值得买", "买得起", "要不要买", "换", "升级"]
            .contains { q.contains($0) }
    }

    /// 评估「能不能买 X（¥Y）」。
    public static func evaluate(
        question: String,
        transactions: [Transaction],
        accounts: [Account],
        recurring: [RecurringSeries],
        constitutionBufferMinor: Int64?,
        reference: Date,
        currency: CurrencyCode,
        timeZone: TimeZone,
        /// 可用现金（**来自 `FinancialSnapshot` 的账本重放结果**）。
        /// 不传则回落到旧口径（期初 + 本月净流）——那会漏掉跨月结转与校准，
        /// 仅用于兼容历史测试；生产调用必须传。
        availableCashMinor: Int64? = nil,
        /// 账本完整性：决定这条结论能否作为"确定结论"发布（P0-4 发布门）。
        dataCompleteness: FinancialSnapshot.Completeness = .complete
    ) -> DecisionAnswer {
        // 意图与金额/物品解析（复用 NL 规则引擎，金额恒正）
        let parsed = ChineseRuleParser.parse(question)
        guard let amount = parsed.extraction.amount, amount.minorUnits > 0 else {
            return DecisionAnswer(
                question: question, item: parsed.extraction.merchant ?? "该商品",
                amountMinor: 0,
                headline: "没有识别到金额。可以这样说：「能不能买 ¥3,000 的电脑」。",
                options: [DecisionOption(label: "暂不决定", isNoAction: true, verdict: .neutral, minimumCashAfterMinor: nil, impact: "")],
                whatWouldChange: [], calculations: [], caveats: [],
                sufficiency: .d0None
            )
        }
        let item = parsed.extraction.merchant ?? "该商品"

        // **发布门（P0-4）**：数据不足以支撑"能不能买"时，不输出任何可行/不可行判断，
        // 只解释为什么给不了——避免用不完整账本给出一个看起来确定的结论。
        let conclusionVerdict = FinancialConclusionGate.verdict(for: dataCompleteness)
        guard conclusionVerdict.allowsAnyConclusion else {
            return DecisionAnswer(
                question: question, item: item, amountMinor: amount.minorUnits,
                headline: "账本数据不足或存在损坏，暂时不能判断「能不能买」。修好数据后再问我一次。",
                options: [DecisionOption(
                    label: "暂不决定", isNoAction: true, verdict: .neutral,
                    minimumCashAfterMinor: nil,
                    impact: conclusionVerdict.disclosure ?? "数据不完整"
                )],
                whatWouldChange: ["数据完整后再评估"], calculations: [],
                caveats: [conclusionVerdict.disclosure ?? "数据不完整"],
                sufficiency: .d0None
            )
        }

        // 数据充分性：首笔交易距今 <14 天 → 只能给 D2 以下的保守结论
        let expenseDates = transactions.filter { $0.type == .expense && $0.countsTowardTotals }.map(\.occurredAt).sorted()
        let observedDays = expenseDates.first.map { Int(reference.timeIntervalSince($0) / 86_400) } ?? 0
        let sufficiency: DecisionDataSufficiency = observedDays >= 90 ? .d4Strong : observedDays >= 60 ? .d3Usable : observedDays >= 14 ? .d2Limited : .d1Minimal

        // 可用现金 = 快照重放结果。**旧口径（期初 + 本月净流）会漏掉跨月结转与校准**，
        // 只在调用方没给快照时作为兼容回退（生产路径必须传）。
        // 旧口径回退也必须按**币种 + 在用状态**过滤（B-20/B-18）：
        // 把外币账户当人民币相加、把归档账户的余额当"能花的钱"，都是静默算错。
        let legacyCashLike = accounts
            .filter {
                ($0.type == .cash || $0.type == .bank || $0.type == .eWallet)
                    && $0.currency == currency && $0.status == .active
            }
            .reduce(Int64(0)) { $0 + $1.initialBalanceMinor }
        let monthStart = (calendar(for: timeZone).date(from: calendar(for: timeZone).dateComponents([.year, .month], from: reference)))!
        let flow = CashflowEngine.cashflow(
            transactions: transactions,
            period: currentMonthToDateInterval(reference: reference, calendar: calendar(for: timeZone)),
            currency: currency
        )
        let availableCash = availableCashMinor ?? (legacyCashLike + flow.netMinor)

        // 硬约束：宪法缓冲（用户认定绝不可跌破）
        let buffer = constitutionBufferMinor ?? 0

        // 未来 30 天义务：周期支出中位额 × 到期次数（≤2 次）+ 日均日常消费 × 30
        // **与 Safe-to-Spend 同一套义务口径**（B-16）：按 nextExpectedAt 落在未来 30 天内的次数计，
        // 已逾期（nextExpectedAt < reference）不计入。此前用 lastOccurredAt+间隔猜"是否到期×2"，
        // 与首页算出来的义务金额必然不同——同一个用户会看到两个"未来义务"。
        var obligations: Int64 = 0
        for series in recurring where series.currency == currency {
            let days = series.nextExpectedAt.timeIntervalSince(reference) / 86_400
            guard days >= 0, days <= 30 else { continue }
            obligations += series.medianAmountMinor
            if days + Double(series.intervalDays) <= 30 { obligations += series.medianAmountMinor }
        }
        let dailyPace = dailyExpensePace(transactions: transactions, reference: reference, currency: currency)
        // 日支出 σ（置信度「预测稳定度」维度用）：近 30 天逐日支出的标准差
        let dailySigma: Double = {
            let window = DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference)
            var daily: [Double] = []
            for offset in 0..<30 {
                let dayStart = window.start.addingTimeInterval(Double(offset) * 86_400)
                let dayInterval = DateInterval(start: dayStart, duration: 86_400)
                let total = transactions.reduce(Double(0)) { sum, t in
                    guard t.type == .expense, t.countsTowardTotals,
                          t.amount.currency == currency, containsHalfOpen(t.occurredAt, dayInterval) else { return sum }
                    return sum + Double(t.amount.minorUnits)
                }
                daily.append(total)
            }
            let count = Double(daily.count)
            guard count > 0 else { return 0 }
            let mean = daily.reduce(0, +) / count
            return sqrt(daily.reduce(0) { $0 + pow($1 - mean, 2) } / count)
        }()
        let routinePace = Int64((dailyPace * 30).rounded())
        let buyable = availableCash - buffer - obligations - routinePace - amount.minorUnits

        let calculations = [
            // 口径说明必须诚实：传了快照就是账本重放结果；没传才是旧口径回退。
            (availableCashMinor == nil
                ? "可用现金（旧口径：期初余额 + 本月净流）= \(money(availableCash))"
                : "可用现金（账本重放快照）= \(money(availableCash))"),
            "硬约束缓冲（宪法）= \(money(buffer))",
            "未来 30 天义务 ≈ 周期扣费 \(money(obligations)) + 日常节奏 \(money(routinePace))",
            "买后剩余 = \(money(availableCash)) − \(money(buffer)) − \(money(obligations + routinePace)) − \(money(amount.minorUnits)) = \(money(buyable))",
        ]

        // Minimum Cash Path：未来 30 天逐日推演（Scenario 隔离——只读计算，不写任何状态）
        let buyNowPath = cashPath(
            starting: availableCash - amount.minorUnits,
            dailyPace: dailyPace, buffer: buffer, reference: reference, calendar: calendar(for: timeZone)
        )
        let noActionPath = cashPath(
            starting: availableCash,
            dailyPace: dailyPace, buffer: buffer, reference: reference, calendar: calendar(for: timeZone)
        )
        let buyNowMin = buyNowPath.minimum
        let noActionMin = noActionPath.minimum

        // O0-O9 目标检查（INV-12：O0-O4 硬门失败即不可行，不可被效用抵消）
        let buyNowChecks: [ObjectiveCheck] = [
            ObjectiveCheck(
                level: .o2HardConstraint,
                passed: buffer == 0 || buyNowPath.minimum >= buffer,
                reason: buffer == 0 ? "未设置最低现金缓冲" : "30 天最低现金 \(money(buyNowPath.minimum)) \(buyNowPath.minimum >= buffer ? "≥" : "<") 缓冲 \(money(buffer))"
            ),
            ObjectiveCheck(
                level: .o3Liquidity,
                passed: buyNowPath.minimum >= 0,
                reason: buyNowPath.minimum >= 0 ? "现金路径全程为正" : "现金将在 30 天内耗尽"
            ),
            ObjectiveCheck(
                level: .o8Optimization,
                passed: buyable >= 0,
                reason: buyable >= 0 ? "有 \(money(buyable)) 余量" : "超出预算 \(money(-buyable))"
            ),
        ]
        let hardGate = ObjectiveGate.evaluate(buyNowChecks)

        var options: [DecisionOption] = []
        var headline: String
        var whatWouldChange: [String] = []
        var caveats: [String] = ["这是基于你本地账本的计算，不构成消费建议；决定权在你。"]
        if let disclosure = conclusionVerdict.disclosure { caveats.append(disclosure) }

        // 硬约束必须控制最终结论（C-07）：此前 buyable >= 0 就直接判"买得起"，
        // 即使 O0–O4 硬门已经失败——那等于"硬约束不可被收益抵消"的规则没生效。
        let hardBlocked = hardGate.blocked
        if buyable >= 0, !hardBlocked {
            options.append(DecisionOption(
                label: "现在买 \(money(amount.minorUnits))",
                isNoAction: false,
                verdict: conclusionVerdict.allowsAssertiveNumbers ? .feasible : .neutral,
                minimumCashAfterMinor: buyNowMin,
                impact: "买后 30 天最低现金约 \(money(buyNowMin))，仍在缓冲线之上。",
                minimumCashDate: buyNowPath.minimumDate, recoveryDate: buyNowPath.recoveryDate,
                objectiveChecks: buyNowChecks
            ))
            options.append(DecisionOption(
                label: "再等 30 天看看",
                isNoAction: false, verdict: .neutral,
                minimumCashAfterMinor: noActionMin,
                impact: "保持现金充裕；30 天后若仍想要，余量会更充足。",
                minimumCashDate: noActionPath.minimumDate, recoveryDate: noActionPath.recoveryDate
            ))
            headline = (conclusionVerdict.allowsAssertiveNumbers ? "" : "（暂定）")
                + "买得起，但不一定划算。可用余量 \(money(buyable))。"
            whatWouldChange = ["若价格降到 \(money(amount.minorUnits - min(amount.minorUnits, buyable / 2))) 以下，余量明显更从容"]
        } else {
            let shortfall = -buyable
            options.append(DecisionOption(
                label: "现在买 \(money(amount.minorUnits))",
                isNoAction: false, verdict: .infeasible,
                minimumCashAfterMinor: buyNowMin,
                impact: "会击穿你的最低现金缓冲：买后最低点 \(money(buyNowMin)) < 缓冲 \(money(buffer))。"
                    + (buyNowPath.recoveryDate.map { "预计 \(Self.shortDate($0, calendar: calendar(for: timeZone))) 回到缓冲线之上。" } ?? "30 天内不会自然恢复。"),
                minimumCashDate: buyNowPath.minimumDate, recoveryDate: buyNowPath.recoveryDate,
                objectiveChecks: buyNowChecks
            ))
            let daysToAfford = dailyPace > 0 ? Int(ceil(Double(shortfall) / (dailyPace * 0.5))) : 0
            options.append(DecisionOption(
                label: daysToAfford > 0 ? "攒 \(max(7, daysToAfford)) 天再买" : "先攒钱再买",
                isNoAction: false, verdict: .neutral,
                minimumCashAfterMinor: noActionMin,
                impact: daysToAfford > 0 ? "按你一半的日常结余速度，约 \(max(7, daysToAfford)) 天后可达标。" : "需要先减少日常支出。",
                minimumCashDate: noActionPath.minimumDate, recoveryDate: noActionPath.recoveryDate
            ))
            headline = hardBlocked
                ? "现在不建议买：\(hardGate.reason ?? "硬约束未满足")"
                : "现在不建议买：会击穿你的最低现金缓冲，缺口 \(money(shortfall))。"
            whatWouldChange = [
                "若现金缓冲要求从 \(money(buffer)) 降到 \(money(max(0, buffer - shortfall)))，结论会改变",
                "若额外存入 \(money(shortfall))，结论会改变",
            ]
        }
        // INV-13：No-Action 必须存在且进入同一评估框架
        options.append(DecisionOption(
            label: "不买（No-Action）",
            isNoAction: true,
            verdict: buyable >= 0 ? .neutral : .recommended,
            minimumCashAfterMinor: noActionMin,
            impact: "维持现状，30 天最低现金 \(money(noActionMin))。永远保留「不买」这个选项。",
            minimumCashDate: noActionPath.minimumDate, recoveryDate: noActionPath.recoveryDate
        ))

        // 分解置信度（规格 186990）：数据充分度 / 历史覆盖 / 预测稳定度 / 义务可见度
        let confidence = DecisionConfidenceBuilder.build(
            sufficiency: sufficiency,
            transactions: transactions,
            recurringCount: recurring.count,
            dailyPace: dailyPace,
            dailySigma: dailySigma,
            currency: currency,
            reference: reference
        )
        return DecisionAnswer(
            question: question, item: item, amountMinor: amount.minorUnits,
            headline: headline, options: options,
            whatWouldChange: whatWouldChange,
            calculations: calculations,
            caveats: caveats,
            sufficiency: sufficiency,
            confidence: confidence,
            hardGate: hardGate
        )
    }

    // MARK: - Helpers

    static func shortDate(_ date: Date, calendar: Calendar) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = calendar
        formatter.dateFormat = "M月d日"
        return formatter.string(from: date)
    }

    private static func calendar(for timeZone: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }

    static func dailyExpensePace(transactions: [Transaction], reference: Date, currency: CurrencyCode) -> Double {
        let interval = DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference)
        let total = transactions.reduce(Int64(0)) { sum, t in
            guard t.countsTowardTotals,
                  t.amount.currency == currency, t.type == .expense,
                  containsHalfOpen(t.occurredAt, interval) else { return sum }
            return sum + t.amount.minorUnits
        }
        return Double(total) / 30.0
    }

    /// Minimum Cash Path：假设未来 30 天按日均日常消费匀速流出，返回最低点（Scenario 隔离的只读推演）。
    static func minCashPath(starting: Int64, dailyPace: Double, buffer: Int64, reference: Date) -> Int64 {
        Int64((Double(starting) - dailyPace * 30).rounded())
    }

    /// 逐日现金路径（不只看月底余额：中途击穿比终点更低更危险）。
    /// 规格 §23 要求 Minimum Cash / Minimum Cash Date / Buffer Breach / Recovery Date 四件齐全。
    public static func cashPath(
        starting: Int64, dailyPace: Double, buffer: Int64,
        days: Int = 30, reference: Date, calendar: Calendar
    ) -> CashPath {
        var balance = starting
        var minimum = starting
        var minimumDate = reference
        var breachDate: Date?
        var recoveryDate: Date?
        for day in 1...max(1, days) {
            balance -= Int64(dailyPace.rounded())
            let date = calendar.date(byAdding: .day, value: day, to: reference) ?? reference
            if balance < minimum {
                minimum = balance
                minimumDate = date
            }
            if breachDate == nil, balance < buffer {
                breachDate = date
            } else if breachDate != nil, recoveryDate == nil, balance >= buffer {
                recoveryDate = date
            }
        }
        return CashPath(minimum: minimum, minimumDate: minimumDate,
                        breachDate: breachDate, recoveryDate: recoveryDate)
    }
}

/// 逐日现金路径结果（四要素齐全，供 UI 与决策解释使用）。
public struct CashPath: Hashable, Sendable {
    public let minimum: Int64
    public let minimumDate: Date
    public let breachDate: Date?
    public let recoveryDate: Date?
}

