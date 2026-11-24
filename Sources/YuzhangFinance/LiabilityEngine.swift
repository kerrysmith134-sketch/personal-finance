import Foundation
import YuzhangDomain
import YuzhangShared

// C12-B：负债引擎——条款 + 账本余额 → 当期快照；多笔负债 → 组合；再加还债规划。
// 全部确定性（注入日历），金额走安全整数；利息/最低还款是**估算**并如实标注。

public enum LiabilityEngine {
    public static func snapshot(
        terms: LiabilityTerms,
        balanceMinor: Int64,
        now: Date,
        calendar: Calendar = .current,
        currency: CurrencyCode = .cny
    ) -> LiabilitySnapshot {
        // 账本口径：负债账户余额为负（花出去的是欠款）；正余额（多还了）不算负债
        let balance = balanceMinor
        let outstanding: Int64 = balance < 0 ? -balance : 0

        let limit = terms.creditLimitMinor
        let available: Int64? = limit.map { SafeInt64.subtracting($0, outstanding) }
        let utilization: Double? = {
            guard let limit, limit > 0 else { return nil }
            return Double(outstanding) / Double(limit)
        }()

        let period = statementPeriod(
            statementDay: terms.statementDay, now: now, calendar: calendar
        )
        let dueDate = period.flatMap {
            paymentDueDate(
                statementPeriod: $0, dueDay: terms.dueDay, statementDay: terms.statementDay,
                calendar: calendar
            )
        }

        return LiabilitySnapshot(
            accountID: terms.accountID,
            kind: terms.kind,
            outstandingMinor: outstanding,
            creditLimitMinor: limit,
            availableCreditMinor: available,
            utilization: utilization,
            statementPeriod: period,
            paymentDueDate: dueDate,
            minimumPaymentDueMinor: minimumPayment(terms: terms, outstanding: outstanding),
            estimatedMonthlyInterestMinor: monthlyInterest(terms: terms, outstanding: outstanding),
            estimatedMonthlyFeeMinor: monthlyFee(terms: terms),
            currency: currency
        )
    }

    public static func portfolio(
        terms: [LiabilityTerms],
        balances: [AccountID: Int64],
        now: Date,
        calendar: Calendar = .current,
        currencies: [AccountID: CurrencyCode] = [:]
    ) -> LiabilityPortfolioSnapshot {
        let snapshots = terms.map { item in
            snapshot(
                terms: item, balanceMinor: balances[item.accountID] ?? 0,
                now: now, calendar: calendar,
                currency: currencies[item.accountID] ?? .cny
            )
        }
        // 只汇总参考币种（CNY）；外币负债单独列出，不混币相加。
        let domestic = snapshots.filter { $0.currency == .cny }
        let foreign = snapshots.filter { $0.currency != .cny }
        let totalOutstanding = domestic.reduce(Int64(0)) { SafeInt64.adding($0, $1.outstandingMinor) }
        let totalLimit: Int64? = domestic.allSatisfy { $0.creditLimitMinor == nil }
            ? nil
            : domestic.reduce(Int64(0)) { SafeInt64.adding($0, $1.creditLimitMinor ?? 0) }
        let totalMinimum = domestic.reduce(Int64(0)) { SafeInt64.adding($0, $1.minimumPaymentDueMinor) }
        let totalInterest = domestic.reduce(Int64(0)) { SafeInt64.adding($0, $1.estimatedMonthlyInterestMinor) }
        let totalFee = domestic.reduce(Int64(0)) { SafeInt64.adding($0, $1.estimatedMonthlyFeeMinor) }
        var foreignOutstanding: [CurrencyCode: Int64] = [:]
        for item in foreign {
            foreignOutstanding[item.currency] = SafeInt64.adding(
                foreignOutstanding[item.currency] ?? 0, item.outstandingMinor
            )
        }
        let weightedAPR: Int? = {
            guard totalOutstanding > 0 else { return nil }
            let weighted = snapshots.reduce(0.0) { partial, item in
                partial + Double(item.outstandingMinor) * Double(aprOf(item, terms: terms))
            }
            return Int((weighted / Double(totalOutstanding)).rounded())
        }()
        let nextDue = snapshots.compactMap(\.paymentDueDate).min()

        let headline: String
        if totalOutstanding == 0, snapshotCount(snapshots) > 0 {
            headline = "目前没有未还负债。"
        } else if snapshots.isEmpty {
            headline = "还没有登记负债条款。"
        } else {
            var text = "未还合计 \(MoneyText.format(minor: totalOutstanding))"
            if totalMinimum > 0 {
                text += "；本月最低还款约 \(MoneyText.format(minor: totalMinimum))"
            }
            if totalInterest > 0 {
                text += "；利息估算约 \(MoneyText.format(minor: totalInterest))/月"
            }
            if !foreignOutstanding.isEmpty {
                text += "；另有外币负债未并入合计（\(foreignOutstanding.keys.map(\.rawValue).sorted().joined(separator: "、"))）"
            }
            headline = text + "。"
        }
        return LiabilityPortfolioSnapshot(
            liabilities: snapshots,
            totalOutstandingMinor: totalOutstanding,
            totalCreditLimitMinor: totalLimit,
            weightedAPRBps: weightedAPR,
            totalMinimumPaymentMinor: totalMinimum,
            totalEstimatedMonthlyInterestMinor: totalInterest,
            totalEstimatedMonthlyFeeMinor: totalFee,
            foreignOutstanding: foreignOutstanding,
            nextDueDate: nextDue,
            headline: headline
        )
    }

    // MARK: - 内部

    private static func snapshotCount(_ snapshots: [LiabilitySnapshot]) -> Int { snapshots.count }

    private static func aprOf(_ snapshot: LiabilitySnapshot, terms: [LiabilityTerms]) -> Int {
        terms.first { $0.accountID == snapshot.accountID }?.aprBps ?? 0
    }

    private static func minimumPayment(terms: LiabilityTerms, outstanding: Int64) -> Int64 {
        guard outstanding > 0 else { return 0 }
        let byRate: Int64 = {
            guard let bps = terms.minimumPaymentBps, bps > 0 else { return 0 }
            return Int64((Double(outstanding) * Double(bps) / 10_000.0).rounded(.up))
        }()
        let floor = terms.minimumPaymentMinor ?? 0
        let candidate = max(byRate, floor)
        return min(outstanding, candidate)
    }

    private static func monthlyFee(terms: LiabilityTerms) -> Int64 {
        guard let annual = terms.annualFeeMinor, annual > 0 else { return 0 }
        return max(0, annual / 12)
    }

    private static func monthlyInterest(terms: LiabilityTerms, outstanding: Int64) -> Int64 {
        guard outstanding > 0, terms.aprBps > 0 else { return 0 }
        let interest = Double(outstanding) * Double(terms.aprBps) / 10_000.0 / 12.0
        return max(0, SafeInt64.convertingSaturating(interest.rounded()))
    }

    /// 当前账单周期：最近一个"账单日"到下一个账单日（半开区间）。
    private static func statementPeriod(
        statementDay: Int?, now: Date, calendar: Calendar
    ) -> DateInterval? {
        guard let day = statementDay else { return nil }
        guard let last = mostRecentStatementDay(day, onOrBefore: now, calendar: calendar) else {
            return nil
        }
        guard let next = calendar.date(byAdding: .month, value: 1, to: last) else { return nil }
        return next > last ? DateInterval(start: last, end: next) : nil
    }

    private static func mostRecentStatementDay(
        _ day: Int, onOrBefore now: Date, calendar: Calendar
    ) -> Date? {
        let components = calendar.dateComponents([.year, .month], from: now)
        guard let year = components.year, let month = components.month else { return nil }
        // 当月构造（月末夹取）；若 > now，**按年月分量**回退一个月再构造。
        // 不能用 `date(byAdding: .month, value: -1)`：从滚位日（如 2月31日→3月3日）
        // 回退一个月得到的是 2月3日，不是夹取后的 2月28日/上月的 31 日。
        guard var candidate = dateClamped(year: year, month: month, day: day, calendar: calendar) else {
            return nil
        }
        if candidate > now {
            let (previousYear, previousMonth) = month == 1 ? (year - 1, 12) : (year, month - 1)
            candidate = dateClamped(year: previousYear, month: previousMonth, day: day, calendar: calendar)
                ?? candidate
        }
        return candidate
    }

    /// "某年某月的第 N 天"：N 超过当月天数时**夹取到当月最后一天**。
    ///
    /// 直接 `components.day = N` 会滚位（2月31日 → 3月2/3日），把账单周期/还款日
    /// 错位一个月（备忘录 recurring-plans 同类坑：月末夹取要从原始 day 重算）。


    private static func paymentDueDate(
        statementPeriod: DateInterval, dueDay: Int?, statementDay: Int?, calendar: Calendar
    ) -> Date? {
        guard let dueDay else { return nil }
        let statementClose = statementPeriod.start
        let components = calendar.dateComponents([.year, .month], from: statementClose)
        guard let year = components.year, let month = components.month else { return nil }
        guard var due = dateClamped(year: year, month: month, day: dueDay, calendar: calendar) else {
            return nil
        }
        // 还款日**不晚于**账单日 = 次月还（次月分量**重新夹取**——2月无30/31日时取月末，
        // 不用 +1 month：1月30日 +1月 会滚成 3月2日）。
        // 相等也算次月：账单日与还款日同一天没有意义（如 31/31 → 下月 31 日，夹取当月月末）。
        if let statementDay, dueDay <= statementDay {
            let (nextYear, nextMonth) = month == 12 ? (year + 1, 1) : (year, month + 1)
            due = dateClamped(year: nextYear, month: nextMonth, day: dueDay, calendar: calendar) ?? due
        }
        return due
    }
}

// MARK: - 还债规划（雪球 / 雪崩）

public enum DebtPayoffStrategy: String, Sendable, CaseIterable {
    case snowball
    case avalanche

    public var displayName: String {
        switch self {
        case .snowball: return "先还小额（雪球）"
        case .avalanche: return "先还高息（雪崩）"
        }
    }
}

public struct DebtPayoffInput: Hashable, Sendable {
    public let accountID: AccountID
    public let outstandingMinor: Int64
    public let aprBps: Int
    public let minimumPaymentMinor: Int64

    public init(accountID: AccountID, outstandingMinor: Int64, aprBps: Int, minimumPaymentMinor: Int64) {
        self.accountID = accountID
        self.outstandingMinor = max(0, outstandingMinor)
        self.aprBps = max(0, aprBps)
        self.minimumPaymentMinor = max(0, minimumPaymentMinor)
    }
}

public struct DebtPayoffPlan: Hashable, Sendable {
    public let strategy: DebtPayoffStrategy
    public let order: [AccountID]
    public let months: Int?
    public let totalInterestMinor: Int64
    public let totalMinimumMinor: Int64
    public let monthlyBudgetMinor: Int64
    public let feasible: Bool
    public let note: String
}

public enum DebtPayoffPlanner {
    /// 固定顺序 + 每月最小还款 + 剩余预算集中打一个目标的模拟。
    /// - 预算是**上限**：不够覆盖最小还款时直接如实说不可行，不画大饼。
    public static func plan(
        liabilities: [DebtPayoffInput],
        monthlyBudgetMinor: Int64,
        strategy: DebtPayoffStrategy,
        maxMonths: Int = 600
    ) -> DebtPayoffPlan {
        let active = liabilities.filter { $0.outstandingMinor > 0 }
        let order = active.sorted { lhs, rhs in
            switch strategy {
            case .snowball:
                if lhs.outstandingMinor != rhs.outstandingMinor {
                    return lhs.outstandingMinor < rhs.outstandingMinor
                }
                return lhs.accountID.rawValue.uuidString < rhs.accountID.rawValue.uuidString
            case .avalanche:
                if lhs.aprBps != rhs.aprBps { return lhs.aprBps > rhs.aprBps }
                return lhs.outstandingMinor < rhs.outstandingMinor
            }
        }.map(\.accountID)

        guard !order.isEmpty else {
            return DebtPayoffPlan(
                strategy: strategy, order: [], months: 0, totalInterestMinor: 0,
                totalMinimumMinor: 0, monthlyBudgetMinor: monthlyBudgetMinor,
                feasible: true, note: "没有未还负债。"
            )
        }

        var balances: [AccountID: Int64] = Dictionary(
            uniqueKeysWithValues: active.map { ($0.accountID, $0.outstandingMinor) }
        )
        let minimums: [AccountID: Int64] = Dictionary(
            uniqueKeysWithValues: active.map { ($0.accountID, $0.minimumPaymentMinor) }
        )
        let minimaSum = active.reduce(Int64(0)) { SafeInt64.adding($0, $1.minimumPaymentMinor) }
        guard monthlyBudgetMinor > 0, monthlyBudgetMinor >= minimaSum else {
            return DebtPayoffPlan(
                strategy: strategy, order: order, months: nil,
                totalInterestMinor: 0, totalMinimumMinor: minimaSum,
                monthlyBudgetMinor: monthlyBudgetMinor, feasible: false,
                note: "每月预算 \(MoneyText.format(minor: monthlyBudgetMinor)) 不够覆盖最低还款 \(MoneyText.format(minor: minimaSum))；先增加预算或与对方协商。"
            )
        }

        var totalInterest: Int64 = 0
        var months = 0
        while months < maxMonths {
            let remaining = active.reduce(Int64(0)) { SafeInt64.adding($0, balances[$1.accountID] ?? 0) }
            if remaining == 0 { break }
            months += 1
            // 1) 计息
            for item in active {
                guard let balance = balances[item.accountID], balance > 0, item.aprBps > 0 else { continue }
                let interest = max(0, SafeInt64.convertingSaturating(
                    (Double(balance) * Double(item.aprBps) / 10_000.0 / 12.0).rounded()
                ))
                totalInterest = SafeInt64.adding(totalInterest, interest)
                balances[item.accountID] = SafeInt64.adding(balance, interest)
            }
            // 2) 最小还款（按顺序）
            var budget = monthlyBudgetMinor
            for accountID in order {
                guard let balance = balances[accountID], balance > 0 else { continue }
                let minimum = min(balance, minimums[accountID] ?? 0)
                let payment = min(budget, minimum)
                if payment <= 0 { continue }
                balances[accountID] = SafeInt64.subtracting(balance, payment)
                budget = SafeInt64.subtracting(budget, payment)
            }
            // 3) 余下预算全部打给顺序里的第一个未还清目标
            if budget > 0 {
                for accountID in order {
                    guard let balance = balances[accountID], balance > 0 else { continue }
                    let payment = min(budget, balance)
                    balances[accountID] = SafeInt64.subtracting(balance, payment)
                    budget = SafeInt64.subtracting(budget, payment)
                    if budget <= 0 { break }
                }
            }
            // 无进展保护（预算被利息吃掉时如实判不可行，不无限循环）
            let after = active.reduce(Int64(0)) { SafeInt64.adding($0, balances[$1.accountID] ?? 0) }
            if after >= remaining, months > 12 {
                return DebtPayoffPlan(
                    strategy: strategy, order: order, months: nil,
                    totalInterestMinor: totalInterest, totalMinimumMinor: minimaSum,
                    monthlyBudgetMinor: monthlyBudgetMinor, feasible: false,
                    note: "按当前预算，利息吃掉了大部分还款额，余额几乎不降；需要提高预算或先处理高息负债。"
                )
            }
        }
        let stillOwing = active.reduce(Int64(0)) { SafeInt64.adding($0, balances[$1.accountID] ?? 0) }
        let feasible = stillOwing == 0
        let note: String
        if feasible {
            note = "按每月 \(MoneyText.format(minor: monthlyBudgetMinor)) 还，约 \(months) 个月还清；利息合计约 \(MoneyText.format(minor: totalInterest))。"
        } else {
            note = "按当前预算 \(maxMonths) 个月内还清不了；需要提高预算或减少新增负债。"
        }
        return DebtPayoffPlan(
            strategy: strategy, order: order, months: feasible ? months : nil,
            totalInterestMinor: totalInterest, totalMinimumMinor: minimaSum,
            monthlyBudgetMinor: monthlyBudgetMinor, feasible: feasible, note: note
        )
    }
}

// MARK: - 贷款摊销（v2）

public struct LoanInstallment: Hashable, Sendable {
    public let period: Int
    public let paymentMinor: Int64
    public let interestMinor: Int64
    public let principalMinor: Int64
    /// 这期还完后的剩余本金。
    public let remainingMinor: Int64
}

public struct LoanSchedule: Hashable, Sendable {
    public let installments: [LoanInstallment]
    public let totalInterestMinor: Int64
    public let months: Int
    public let feasible: Bool
    public let note: String
}

public enum LoanAmortization {
    /// 等额本息近似（按"月供固定、先息后本"逐月模拟；最后一期可能小于月供）。
    /// 月供 ≤ 当月利息时永远还不完 → 如实判不可行。
    public static func schedule(
        principalMinor: Int64,
        aprBps: Int,
        monthlyPaymentMinor: Int64,
        oneTimeExtraMinor: Int64 = 0,
        oneTimeExtraMonth: Int = 1,
        maxMonths: Int = 600
    ) -> LoanSchedule {
        guard principalMinor > 0 else {
            return LoanSchedule(installments: [], totalInterestMinor: 0, months: 0,
                                feasible: true, note: "没有未还本金。")
        }
        guard monthlyPaymentMinor > 0 else {
            return LoanSchedule(installments: [], totalInterestMinor: 0, months: 0,
                                feasible: false, note: "月供为 0，无法摊销。")
        }
        var balance = principalMinor
        var totalInterest: Int64 = 0
        var rows: [LoanInstallment] = []
        for period in 1...maxMonths {
            let interest = max(0, SafeInt64.convertingSaturating(
                (Double(balance) * Double(max(0, aprBps)) / 10_000.0 / 12.0).rounded()
            ))
            if monthlyPaymentMinor <= interest {
                return LoanSchedule(
                    installments: rows, totalInterestMinor: totalInterest,
                    months: rows.count, feasible: false,
                    note: "月供 \(MoneyText.format(minor: monthlyPaymentMinor)) 不足以覆盖利息 \(MoneyText.format(minor: interest))，本金永远还不完。"
                )
            }
            let payment = min(monthlyPaymentMinor, SafeInt64.adding(balance, interest))
            let principalPaid = min(balance, SafeInt64.subtracting(payment, interest))
            balance = SafeInt64.subtracting(balance, principalPaid)
            totalInterest = SafeInt64.adding(totalInterest, interest)
            // 一次性提前还款：在该期正常还款后额外冲本金
            var extraPaid: Int64 = 0
            if oneTimeExtraMinor > 0, period == oneTimeExtraMonth, balance > 0 {
                extraPaid = min(balance, oneTimeExtraMinor)
                balance = SafeInt64.subtracting(balance, extraPaid)
            }
            rows.append(LoanInstallment(
                period: period, paymentMinor: SafeInt64.adding(payment, extraPaid),
                interestMinor: interest, principalMinor: SafeInt64.adding(principalPaid, extraPaid),
                remainingMinor: balance
            ))
            if balance == 0 { break }
        }
        let feasible = balance == 0
        return LoanSchedule(
            installments: rows, totalInterestMinor: totalInterest, months: rows.count,
            feasible: feasible,
            note: feasible
                ? "按当前月供，约 \(rows.count) 期还清；利息合计约 \(MoneyText.format(minor: totalInterest))。"
                : "按当前月供，\(maxMonths) 期内还清不了；需要提高月供。"
        )
    }
}

// MARK: - 信用卡本期账单（v2：账单周期视图）

public struct LiabilityCycleSummary: Hashable, Sendable {
    public let accountID: AccountID
    public let period: DateInterval
    /// 本期消费（记在该卡上的支出）。
    public let spendMinor: Int64
    /// 本期退款（冲回该卡的退款）。
    public let refundsMinor: Int64
    /// 本期还款（转账进入该卡）。
    public let paymentsMinor: Int64
    /// 本期净增欠款 = 消费 − 退款 − 还款。
    public let netIncreaseMinor: Int64

    public var headline: String {
        "本期消费 \(MoneyText.format(minor: spendMinor))，还款 \(MoneyText.format(minor: paymentsMinor))，净增 \(MoneyText.format(minor: netIncreaseMinor))。"
    }
}

public enum LiabilityCycleEngine {
    /// 从账本交易确定性推出某张负债卡在本期的账单活动。
    /// - 消费：`accountID` 为该卡的支出；
    /// - 退款：该卡的退款（钱回到卡里，减少欠款）；
    /// - 还款：`destinationAccountID` 为该卡的转账。
    public static func evaluate(
        accountID: AccountID,
        transactions: [Transaction],
        period: DateInterval
    ) -> LiabilityCycleSummary {
        var spend: Int64 = 0
        var refunds: Int64 = 0
        var payments: Int64 = 0
        for transaction in transactions where transaction.countsTowardTotals {
            guard period.contains(transaction.occurredAt) else { continue }
            if transaction.accountID == accountID, transaction.type == .expense {
                spend = SafeInt64.adding(spend, transaction.amount.minorUnits)
            } else if transaction.accountID == accountID, transaction.type == .refund {
                refunds = SafeInt64.adding(refunds, transaction.amount.minorUnits)
            } else if transaction.type == .transfer, transaction.destinationAccountID == accountID {
                payments = SafeInt64.adding(payments, transaction.amount.minorUnits)
            }
        }
        return LiabilityCycleSummary(
            accountID: accountID, period: period,
            spendMinor: spend, refundsMinor: refunds, paymentsMinor: payments,
            netIncreaseMinor: SafeInt64.subtracting(
                SafeInt64.subtracting(spend, refunds), payments
            )
        )
    }
}

// MARK: - 账单留档（v3）

public enum LiabilityStatementArchiver {
    /// 最近 `count` 个**已结束**的账单周期（最新在前）。
    /// 例：statementDay=5、今天 11-20 → [10-05, 11-05)、[09-05, 10-05)。
    public static func closedCycles(
        statementDay: Int, now: Date, calendar: Calendar = .current, count: Int = 2
    ) -> [DateInterval] {
        guard count > 0 else { return [] }
        guard let current = currentPeriod(statementDay: statementDay, now: now, calendar: calendar) else {
            return []
        }
        var result: [DateInterval] = []
        var end = current.start
        for _ in 0..<count {
            // 回步要按"上个月的第 N 日（夹取）"算：Feb 28 -1 month = Jan 28，
            // 而上一周期起点是 Jan 31（账单日 31 的卡）——/+1 month 步进在 29-31 日卡上必错位。
            let comps = calendar.dateComponents([.year, .month], from: end)
            guard let year = comps.year, let month = comps.month else { break }
            let (previousYear, previousMonth) = month == 1 ? (year - 1, 12) : (year, month - 1)
            guard let start = dateClamped(
                year: previousYear, month: previousMonth, day: statementDay, calendar: calendar
            ) else { break }
            guard start < end else { break }
            result.append(DateInterval(start: start, end: end))
            end = start
        }
        return result
    }

    /// 为一笔负债算出最近 `count` 期已结束账单的留档摘要。
    public static func buildStatements(
        terms: LiabilityTerms,
        transactions: [Transaction],
        now: Date,
        calendar: Calendar = .current,
        count: Int = 2
    ) -> [LiabilityStatement] {
        guard let statementDay = terms.statementDay else { return [] }
        return closedCycles(statementDay: statementDay, now: now, calendar: calendar, count: count)
            .map { period in
                let summary = LiabilityCycleEngine.evaluate(
                    accountID: terms.accountID, transactions: transactions, period: period
                )
                return LiabilityStatement(
                    accountID: terms.accountID,
                    periodStart: period.start, periodEnd: period.end,
                    spendMinor: summary.spendMinor,
                    refundsMinor: summary.refundsMinor,
                    paymentsMinor: summary.paymentsMinor,
                    netIncreaseMinor: summary.netIncreaseMinor,
                    createdAt: now
                )
            }
    }

    private static func currentPeriod(
        statementDay: Int, now: Date, calendar: Calendar
    ) -> DateInterval? {
        // 与 LiabilityEngine 同一夹取口径（29/30/31 的卡归档周期 = 当月该日或月末，
        // 与当期视图一致；此前 min(28) 让它们的归档周期每月错位 1-3 天）。
        let components = calendar.dateComponents([.year, .month], from: now)
        guard let year = components.year, let month = components.month else { return nil }
        guard var candidate = dateClamped(
            year: year, month: month, day: max(1, statementDay), calendar: calendar
        ) else { return nil }
        if candidate > now {
            let (previousYear, previousMonth) = month == 1 ? (year - 1, 12) : (year, month - 1)
            guard let previous = dateClamped(
                year: previousYear, month: previousMonth, day: max(1, statementDay), calendar: calendar
            ) else { return nil }
            candidate = previous
        }
        guard let next = calendar.date(byAdding: .month, value: 1, to: candidate),
              next > candidate else { return nil }
        return DateInterval(start: candidate, end: next)
    }
}


// MARK: - 提前还款模拟（v4）

public struct EarlyRepaymentImpact: Hashable, Sendable {
    public let baseline: LoanSchedule
    public let accelerated: LoanSchedule
    public let interestSavedMinor: Int64
    public let monthsSaved: Int
    public let note: String
}

public enum EarlyRepaymentSimulator {
    /// 第 `month` 期正常还款后，一次性多还 `extraMinor`，对比原本要付的利息与期数。
    /// 多还超过剩余本金时按剩余本金封顶（不会多付）。
    public static func impact(
        principalMinor: Int64, aprBps: Int, monthlyPaymentMinor: Int64,
        extraMinor: Int64, month: Int = 1
    ) -> EarlyRepaymentImpact {
        let baseline = LoanAmortization.schedule(
            principalMinor: principalMinor, aprBps: aprBps,
            monthlyPaymentMinor: monthlyPaymentMinor
        )
        let accelerated = LoanAmortization.schedule(
            principalMinor: principalMinor, aprBps: aprBps,
            monthlyPaymentMinor: monthlyPaymentMinor,
            oneTimeExtraMinor: extraMinor, oneTimeExtraMonth: month
        )
        guard extraMinor > 0, baseline.feasible else {
            return EarlyRepaymentImpact(
                baseline: baseline, accelerated: accelerated,
                interestSavedMinor: 0, monthsSaved: 0,
                note: baseline.feasible ? "输入多还金额后，才能算省下多少利息。" : baseline.note
            )
        }
        let saved = max(0, SafeInt64.subtracting(
            baseline.totalInterestMinor, accelerated.totalInterestMinor
        ))
        let monthsSaved = max(0, baseline.months - accelerated.months)
        let note: String
        if !accelerated.feasible {
            note = "按当前月供加这笔多还，仍无法在期限内还清（月供可能低于利息）。"
        } else if saved == 0 && monthsSaved == 0 {
            note = "这笔多还对这个贷款的利息/期数没有可见影响（可能已还清或金额太小）。"
        } else {
            note = "多还 \(MoneyText.format(minor: extraMinor)) 可少付利息约 \(MoneyText.format(minor: saved))，提前 \(monthsSaved) 期还清。"
        }
        return EarlyRepaymentImpact(
            baseline: baseline, accelerated: accelerated,
            interestSavedMinor: saved, monthsSaved: monthsSaved, note: note
        )
    }
}


/// "某年某月的第 N 天"：N 超过当月天数时**夹取到当月最后一天**。
/// LiabilityEngine 与 LiabilityStatementArchiver 共用（同一夹取口径）。
/// 直接 `components.day = N` 会滚位（2月31日 → 3月2/3日），把账单周期/还款日
/// 错位一个月（备忘录 recurring-plans 同类坑：月末夹取要从原始 day 重算）。
private func dateClamped(year: Int, month: Int, day: Int, calendar: Calendar) -> Date? {
    guard let first = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
          let dayRange = calendar.range(of: .day, in: .month, for: first) else {
        return nil
    }
    let lastDay = dayRange.lowerBound + dayRange.count - 1
    return calendar.date(from: DateComponents(year: year, month: month, day: min(day, lastDay)))
}
