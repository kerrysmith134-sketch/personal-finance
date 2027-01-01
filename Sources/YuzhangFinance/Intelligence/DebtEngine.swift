import Foundation
import YuzhangDomain
import YuzhangShared

// 债务与贷款引擎（对标 YNAB Loan calculator，但按语账原则实现）：
//   - 确定性：所有金额由本引擎算出，LLM 只负责从自然语言里抽参数与解释
//   - 只读：不写账本（贷款是"如果"的推演，属 Scenario 家族，INV-06）
//   - 可解释：每个结论都给出月供/总利息/节省额，而不是一个"划算"标签
//
// 用途：房贷/车贷/消费贷的月供与总利息、提前还款节省、多笔债务的还款优先序。

public struct AmortizationPlan: Hashable, Sendable {
    /// 每月还款（等额本息）。
    public let monthlyPaymentMinor: Int64
    public let months: Int
    public let totalInterestMinor: Int64
    public let totalPaidMinor: Int64
    public let annualRatePercent: Double
    public let principalMinor: Int64
}

public struct PrepaymentOutcome: Hashable, Sendable {
    /// 利息节省（与不提前还相比）。
    public let interestSavedMinor: Int64
    /// 可提前还清的月数。
    public let monthsSaved: Int
    public let baseline: AmortizationPlan
    public let afterPrepayment: AmortizationPlan
}

public enum DebtEngine {
    /// 期限上限（月）= 100 年。远超任何真实贷款，但足以挡住
    /// "模型给 months=1e9，逐期循环跑到天荒地老"这类输入（那不是崩溃，是卡死）。
    public static let maxMonths = 1_200

    /// 等额本息摊销。利率按年化百分比传入（如 4.1 表示 4.1%）。
    /// 金额用 minor units（分）；内部用 Double 做数学，结果四舍五入回 minor。
    ///
    /// **为什么必须校验 `isFinite`**：`annualRatePercent >= 0` 对 `+inf` 是**成立**的，
    /// 于是 `inf` 会一路推出 `factor = pow(inf, n) = inf`、`payment = inf/inf = NaN`，
    /// 最后 `Int64(NaN.rounded())` 在 Swift 里是 **trap 而不是抛错**（本轮已复现：
    /// `Fatal error: Double value cannot be converted to Int64 because it is either infinite or NaN`）。
    /// 参数来自模型输出（可被提示注入操纵），所以这里必须把"不合法"变成返回 nil。
    public static func amortize(
        principalMinor: Int64,
        annualRatePercent: Double,
        months: Int
    ) -> AmortizationPlan? {
        guard principalMinor > 0, months > 0, months <= maxMonths,
              annualRatePercent.isFinite, annualRatePercent >= 0,
              annualRatePercent <= 1_000 else { return nil }   // ≤1000%：挡住"利率打成天文数字"
        let principal = Double(principalMinor)
        let monthlyRate = annualRatePercent / 100.0 / 12.0

        let payment: Double
        if monthlyRate == 0 {
            payment = principal / Double(months)
        } else {
            let factor = pow(1 + monthlyRate, Double(months))
            payment = principal * monthlyRate * factor / (factor - 1)
        }
        guard payment.isFinite, payment > 0 else { return nil }

        // 逐期摊销求总利息（同时校验：最后一期归零）
        var balance = principal
        var totalInterest: Double = 0
        for _ in 0..<months {
            let interest = balance * monthlyRate
            totalInterest += interest
            balance = balance + interest - payment
        }
        guard totalInterest.isFinite else { return nil }
        let paymentMinor = SafeInt64.convertingSaturating(payment.rounded())
        let interestMinor = SafeInt64.convertingSaturating(totalInterest.rounded())
        return AmortizationPlan(
            monthlyPaymentMinor: paymentMinor,
            months: months,
            totalInterestMinor: interestMinor,
            totalPaidMinor: SafeInt64.adding(principalMinor, interestMinor),
            annualRatePercent: annualRatePercent,
            principalMinor: principalMinor
        )
    }

    /// 提前还款（在第 `atMonth` 个月末一次性还 `prepayMinor`），保持月供不变、缩短期限。
    public static func prepayment(
        principalMinor: Int64,
        annualRatePercent: Double,
        months: Int,
        prepayMinor: Int64,
        atMonth: Int
    ) -> PrepaymentOutcome? {
        guard let baseline = amortize(principalMinor: principalMinor, annualRatePercent: annualRatePercent, months: months),
              prepayMinor > 0, atMonth >= 0, atMonth < months else { return nil }
        let monthlyRate = annualRatePercent / 100.0 / 12.0
        let payment = Double(baseline.monthlyPaymentMinor)

        // 走到 `atMonth` 期末的剩余本金
        var balance = Double(principalMinor)
        var interestPaid: Double = 0
        for _ in 0..<atMonth {
            let interest = balance * monthlyRate
            interestPaid += interest
            balance = balance + interest - payment
        }
        balance -= Double(prepayMinor)
        guard balance > 0 else {
            // 一次性还清
            let paidInterest = SafeInt64.convertingSaturating(interestPaid.rounded())
            let plan = AmortizationPlan(
                monthlyPaymentMinor: baseline.monthlyPaymentMinor, months: atMonth,
                totalInterestMinor: paidInterest,
                totalPaidMinor: SafeInt64.adding(principalMinor, paidInterest),
                annualRatePercent: annualRatePercent, principalMinor: principalMinor
            )
            return PrepaymentOutcome(
                interestSavedMinor: SafeInt64.subtracting(baseline.totalInterestMinor, plan.totalInterestMinor),
                monthsSaved: months - atMonth, baseline: baseline, afterPrepayment: plan
            )
        }

        // 月供不变，继续摊销到清零
        var remainingMonths = 0
        var totalInterest = interestPaid
        while balance > 0, remainingMonths < months * 3 {
            let interest = balance * monthlyRate
            totalInterest += interest
            balance = balance + interest - payment
            remainingMonths += 1
        }
        let planInterest = SafeInt64.convertingSaturating(totalInterest.rounded())
        let plan = AmortizationPlan(
            monthlyPaymentMinor: baseline.monthlyPaymentMinor,
            months: atMonth + remainingMonths,
            totalInterestMinor: planInterest,
            totalPaidMinor: SafeInt64.convertingSaturating((Double(principalMinor) + totalInterest).rounded()),
            annualRatePercent: annualRatePercent,
            principalMinor: principalMinor
        )
        return PrepaymentOutcome(
            interestSavedMinor: SafeInt64.subtracting(baseline.totalInterestMinor, plan.totalInterestMinor),
            monthsSaved: months - plan.months,
            baseline: baseline, afterPrepayment: plan
        )
    }

    // MARK: - 债务优化（审计 P1-9「Debt Optimization Engine」）

    /// 一笔待还的债（信用卡/消费贷/房贷）：余额、年化利率、最低月供。
    public struct DebtObligation: Hashable, Sendable {
        public let name: String
        public let balanceMinor: Int64
        public let annualRatePercent: Double
        public let minimumPaymentMinor: Int64

        public init(name: String, balanceMinor: Int64, annualRatePercent: Double, minimumPaymentMinor: Int64) {
            self.name = name
            self.balanceMinor = balanceMinor
            self.annualRatePercent = annualRatePercent
            self.minimumPaymentMinor = minimumPaymentMinor
        }
    }

    public struct DebtPayoffStep: Hashable, Sendable {
        public let name: String
        /// 第几个月（从 1 起）还清。
        public let paidOffAtMonth: Int
    }

    /// 一条完整的还款路径：月供怎么分、几个月还清、总共付多少利息。
    public struct DebtPayoffPlan: Hashable, Sendable {
        public let strategy: PayoffStrategy?
        /// nil = 只还最低（基线）。
        public let extraMonthlyMinor: Int64
        public let monthsToDebtFree: Int
        public let totalInterestMinor: Int64
        public let totalPaidMinor: Int64
        public let order: [String]
        public let paidOffAt: [DebtPayoffStep]
    }

    public enum DebtOptimizationOutcome: Hashable, Sendable {
        public struct Plans: Hashable, Sendable {
            public let baseline: DebtPayoffPlan
            public let avalanche: DebtPayoffPlan
            public let snowball: DebtPayoffPlan
            /// 数学上省利息更多的那个（相等时取还清更快的）。
            public let recommended: PayoffStrategy
            public let interestSavedMinor: Int64
            public let monthsSaved: Int
        }

        case plans(Plans)
        /// 月供加起来还不够付利息：这样还永远还不清（如实说，不画饼）。
        case neverPaysOff(debt: String, monthlyShortfallMinor: Int64)
        case noDebt
    }

    /// 多笔债务的逐月推演：每笔先还最低，剩余的额外月供按策略砸向目标债；
    /// 还清一笔后它的最低月供**滚入**下一笔（雪球效应）。与"只还最低"的基线比，给出省了多少利息、早了几个月。
    public static func optimize(
        debts: [DebtObligation], extraMonthlyMinor: Int64, maxMonths: Int = maxMonths
    ) -> DebtOptimizationOutcome {
        let active = debts.filter { $0.balanceMinor > 0 }
        guard !active.isEmpty else { return .noDebt }
        let extra = max(0, extraMonthlyMinor)
        // 月利息 > 月供 → 永远还不清（提前判，不靠循环超时）
        let monthlyInterest = active.reduce(0.0) { $0 + Double($1.balanceMinor) * $1.annualRatePercent / 100 / 12 }
        let monthlyOutlay = Double(active.reduce(Int64(0)) { SafeInt64.adding($0, max(0, $1.minimumPaymentMinor)) } + extra)
        if let worst = active.max(by: { Double($0.balanceMinor) * $0.annualRatePercent < Double($1.balanceMinor) * $1.annualRatePercent }),
           monthlyOutlay <= monthlyInterest, monthlyInterest > 0 {
            return .neverPaysOff(
                debt: worst.name,
                monthlyShortfallMinor: SafeInt64.convertingSaturating((monthlyInterest - monthlyOutlay).rounded())
            )
        }
        guard let baseline = simulate(active, extra: 0, strategy: nil, maxMonths: maxMonths),
              let avalanche = simulate(active, extra: extra, strategy: .avalanche, maxMonths: maxMonths),
              let snowball = simulate(active, extra: extra, strategy: .snowball, maxMonths: maxMonths) else {
            return .neverPaysOff(debt: active.map(\.name).joined(separator: "、"), monthlyShortfallMinor: 0)
        }
        let recommended: PayoffStrategy = avalanche.totalInterestMinor < snowball.totalInterestMinor
            || (avalanche.totalInterestMinor == snowball.totalInterestMinor && avalanche.monthsToDebtFree <= snowball.monthsToDebtFree)
            ? .avalanche : .snowball
        let best = recommended == .avalanche ? avalanche : snowball
        return .plans(DebtOptimizationOutcome.Plans(
            baseline: baseline, avalanche: avalanche, snowball: snowball, recommended: recommended,
            interestSavedMinor: max(0, SafeInt64.subtracting(baseline.totalInterestMinor, best.totalInterestMinor)),
            monthsSaved: max(0, baseline.monthsToDebtFree - best.monthsToDebtFree)
        ))
    }

    /// 逐月推演（内部用 Double，月末四舍五入回 minor；上限 maxMonths 个月）。
    /// 已还清债务的最低月供从**下个月**起滚入额外池（雪球效应）。
    static func simulate(
        _ debts: [DebtObligation], extra: Int64, strategy: PayoffStrategy?, maxMonths: Int
    ) -> DebtPayoffPlan? {
        guard debts.count <= 50,
              debts.allSatisfy({ $0.annualRatePercent.isFinite && $0.annualRatePercent >= 0 && $0.annualRatePercent <= 1_000 })
        else { return nil }
        var balances = debts.map { Double($0.balanceMinor) }
        let rates = debts.map { $0.annualRatePercent / 100 / 12 }
        let minimums = debts.map { Double(max(0, $0.minimumPaymentMinor)) }
        var paidOff = [Int?](repeating: nil, count: debts.count)
        var clearedMinimums = 0.0
        var totalInterest = 0.0
        var order: [String] = []
        var month = 0
        let principal = debts.reduce(Int64(0)) { SafeInt64.adding($0, $1.balanceMinor) }

        while balances.contains(where: { $0 > 0.5 }), month < maxMonths {
            month += 1
            // 1) 利息
            for i in debts.indices where balances[i] > 0 {
                let interest = balances[i] * rates[i]
                totalInterest += interest
                balances[i] += interest
            }
            // 2) 最低月供
            for i in debts.indices where balances[i] > 0 {
                let pay = min(balances[i], minimums[i])
                balances[i] -= pay
                if balances[i] <= 0.5 {
                    balances[i] = 0
                    paidOff[i] = month
                    order.append(debts[i].name)
                    clearedMinimums += minimums[i]
                }
            }
            // 3) 额外月供砸向目标债（还清后滚向下一笔）
            var remaining = Double(extra) + clearedMinimums
            while remaining > 0 {
                let targets = debts.indices.filter { balances[$0] > 0 }
                guard let target = targets.min(by: { rank(debts[$0], strategy) < rank(debts[$1], strategy) }) else { break }
                let pay = min(balances[target], remaining)
                balances[target] -= pay
                remaining -= pay
                if balances[target] <= 0.5 {
                    balances[target] = 0
                    paidOff[target] = month
                    order.append(debts[target].name)
                    clearedMinimums += minimums[target]
                }
            }
        }
        guard !balances.contains(where: { $0 > 0.5 }) else { return nil }
        let interestMinor = SafeInt64.convertingSaturating(totalInterest.rounded())
        let steps = debts.indices.compactMap { i in paidOff[i].map { DebtPayoffStep(name: debts[i].name, paidOffAtMonth: $0) } }
            .sorted { $0.paidOffAtMonth < $1.paidOffAtMonth }
        return DebtPayoffPlan(
            strategy: strategy, extraMonthlyMinor: extra, monthsToDebtFree: month,
            totalInterestMinor: interestMinor, totalPaidMinor: SafeInt64.adding(principal, interestMinor),
            order: order, paidOffAt: steps
        )
    }

    /// 目标债排序键：雪崩 = 利率（高优先）；雪球 = 余额（低优先）；nil = 不额外还。
    static func rank(_ debt: DebtObligation, _ strategy: PayoffStrategy?) -> Double {
        switch strategy {
        case .avalanche: return -debt.annualRatePercent
        case .snowball: return Double(debt.balanceMinor)
        case nil: return 0
        }
    }

    /// 多笔债务的还款优先序（额外月供按策略分配）。
    public enum PayoffStrategy: String, Sendable, CaseIterable {
        case avalanche   // 雪崩：优先高利率（数学最优，省利息最多）
        case snowball    // 雪球：优先小额（心理最优，先清掉一笔）

        public var title: String {
            switch self {
            case .avalanche: return "雪崩（先还高利率）"
            case .snowball: return "雪球（先还清小额）"
            }
        }
    }

    public static func payoffOrder(
        debts: [(name: String, balanceMinor: Int64, annualRatePercent: Double)],
        strategy: PayoffStrategy
    ) -> [String] {
        switch strategy {
        case .avalanche:
            return debts.sorted { $0.annualRatePercent > $1.annualRatePercent }.map(\.name)
        case .snowball:
            return debts.sorted { $0.balanceMinor < $1.balanceMinor }.map(\.name)
        }
    }

    /// 从自然语言里抽贷款参数（确定性兜底路径；云端可用时由模型抽取）。
    /// 支持：「房贷 100 万 30 年 4.1%」「贷款 20 万 5 年 3.85 个点」「提前还 10 万」
    public struct ParsedLoanQuestion: Sendable, Equatable {
        public let principalMinor: Int64?
        public let months: Int?
        public let annualRatePercent: Double?
        public let prepayMinor: Int64?
    }

    /// 贷款问题的线索词：**没有这些词就不是在问贷款**。
    /// 此前只看"有没有金额"——"如果每月少花 500" 也被当成贷款本金 ¥500，答成"请补充期限、年利率"。
    static let loanCues = ["房贷", "贷款", "利息", "月供", "还款", "利率", "借款", "车贷", "按揭", "提前还",
                           "负债", "还清", "分期", "每月还", "还多少", "还完", "欠"]

    public static func parseLoanQuestion(_ text: String) -> ParsedLoanQuestion? {
        guard Self.loanCues.contains(where: text.contains) else { return nil }
        // 「提前还」句里有两个真实金额（本金 + 提前还款额），必须按线索词切分分别解析：
        // 只取一个金额会把 100 万本金误当成提前还款额（真实问句踩到过）。
        var principal: Int64?
        var prepay: Int64?
        if let range = text.range(of: "提前还") {
            let head = String(text[..<range.lowerBound])
            let tail = String(text[range.lowerBound...])
            principal = ChineseRuleParser.parse(head).extraction.amount?.minorUnits
            prepay = ChineseRuleParser.parse(tail).extraction.amount?.minorUnits
        } else {
            principal = ChineseRuleParser.parse(text).extraction.amount?.minorUnits
        }

        // 期限：N 年 / N 个月
        var months: Int?
        if let match = firstMatch(#"(\d+)\s*年"#, in: text), let years = Int(match) {
            months = years * 12
        } else if let match = firstMatch(#"(\d+)\s*(?:个月|月)"#, in: text), let value = Int(match) {
            months = value
        }

        // 利率：4.1% / 3.85 个点
        var rate: Double?
        if let match = firstMatch(#"(\d+(?:\.\d+)?)\s*%"#, in: text) {
            rate = Double(match)
        } else if let match = firstMatch(#"(\d+(?:\.\d+)?)\s*个?点"#, in: text) {
            rate = Double(match)
        }

        guard principal != nil || prepay != nil else { return nil }
        return ParsedLoanQuestion(
            principalMinor: principal, months: months,
            annualRatePercent: rate, prepayMinor: prepay
        )
    }

    static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, range: range), match.numberOfRanges > 1,
              let captured = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[captured])
    }
}
