import Foundation
import YuzhangDomain
import YuzhangShared

// Financial OS 级能力（本轮）：
// 1) CashFlowTimelineEngine —— 30 天现金流轨迹（曲线/最低点/击穿日），不再只给一个数字
// 2) PersonalProfileEngine —— 个人财务画像（收入结构/固定支出/储蓄率/行为特征）
//                           「记账数据 → 理解这个人」的确定性中间层（L3 可见面）

// MARK: - 现金流时间轴

public struct CashFlowPoint: Hashable, Sendable {
    public let date: Date
    public let balanceMinor: Int64
}

public struct CashFlowTimeline: Sendable {
    public let points: [CashFlowPoint]
    public let minimum: CashFlowPoint
    public let endBalanceMinor: Int64
    public let bufferMinor: Int64?
    public let breachDate: Date?
    /// 未来 30 天已知义务（周期扣费）
    public let knownObligationsMinor: Int64
}

public enum CashFlowTimelineEngine {
    /// **已验证账本视图**入口（发布路径首选）。
    public static func project(
        view: VerifiedLedgerView,
        recurring: [RecurringSeries],
        expectedIncomeMinor: Int64?,
        incomeDueDate: Date?,
        bufferMinor: Int64?,
        days: Int = 30,
        reference: Date,
        currency: CurrencyCode,
        calendar: Calendar = .current,
        availableCashMinor: Int64? = nil
    ) -> CashFlowTimeline {
        project(
            accounts: view.accounts, transactions: view.transactions,
            recurring: recurring, expectedIncomeMinor: expectedIncomeMinor,
            incomeDueDate: incomeDueDate, bufferMinor: bufferMinor,
            days: days, reference: reference, currency: currency,
            calendar: calendar, availableCashMinor: availableCashMinor
        )
    }

    /// 起始余额同 Safe-to-Spend 口径（现金类账户 + 本月净流），
    /// 按「日均净节奏 + 已知周期扣费 + 预期收入到账」逐日推演。
    /// 纯只读推演（INV-06），不影响账本。
    public static func project(
        accounts: [Account],
        transactions: [Transaction],
        recurring: [RecurringSeries],
        expectedIncomeMinor: Int64?,
        incomeDueDate: Date?,
        bufferMinor: Int64?,
        days: Int = 30,
        reference: Date,
        currency: CurrencyCode,
        calendar: Calendar = .current,
        /// 起点现金（来自账本重放快照）。不传才回落到旧口径（期初 + 本月净流）。
        ///
        /// 这是审计 B-19 点到的"第 4 个引擎"：首页 30 天现金流轨迹此前自己算一套，
        /// 跨月会漏掉上月结转、校准也不进这个口径。
        availableCashMinor: Int64? = nil
    ) -> CashFlowTimeline {
        let cashLike = accounts
            .filter {
                ($0.type == .cash || $0.type == .bank || $0.type == .eWallet)
                    && $0.currency == currency && $0.status == .active
            }
            .reduce(Int64(0)) { $0 + $1.initialBalanceMinor }
        let flow = CashflowEngine.cashflow(
            transactions: transactions,
            period: currentMonthToDateInterval(reference: reference, calendar: calendar),
            currency: currency
        )
        var balance = availableCashMinor ?? (cashLike + flow.netMinor)
        let netDaily = ScenarioEngine.netDailyPace(transactions: transactions, reference: reference, currency: currency)

        // 未来义务按日展开
        var obligationsByDay: [Int: Int64] = [:]
        var knownObligations: Int64 = 0
        for series in recurring where series.currency == currency {
            var due = series.nextExpectedAt
            while due <= reference.addingTimeInterval(Double(days) * 86_400) {
                let offset = dayGap(from: reference, to: due)
                if offset >= 0 {
                    obligationsByDay[offset, default: 0] += series.medianAmountMinor
                    knownObligations += series.medianAmountMinor
                }
                due = due.addingTimeInterval(Double(max(1, series.intervalDays)) * 86_400)
            }
        }

        var points: [CashFlowPoint] = [CashFlowPoint(date: reference, balanceMinor: balance)]
        var minimum = points[0]
        var breachDate: Date?
        let startOfToday = calendar.startOfDay(for: reference)

        for offset in 1...days {
            // 溢出保护（C-23）：Double→Int64 与累加都可能越界；饱和并留日志，
            // 绝不回绕成一个"看起来正常"的负数。
            let daily = SafeInt64.convertingSaturating(netDaily.rounded())
            let (nextBalance, overflowed) = balance.addingReportingOverflow(daily)
            if overflowed {
                YuzhangLog.warning("现金流轨迹累加溢出，已饱和到边界")
                balance = daily >= 0 ? Int64.max : Int64.min
            } else {
                balance = nextBalance
            }
            if let obligations = obligationsByDay[offset] {
                let (next, overflowed) = balance.subtractingReportingOverflow(obligations)
                if overflowed {
                    YuzhangLog.warning("现金流轨迹扣减义务溢出，已饱和到边界")
                    balance = Int64.min
                } else {
                    balance = next
                }
            }
            if let income = expectedIncomeMinor, let due = incomeDueDate,
               calendar.startOfDay(for: due) == calendar.date(byAdding: .day, value: offset, to: startOfToday) {
                let (next, overflowed) = balance.addingReportingOverflow(income)
                if overflowed {
                    YuzhangLog.warning("现金流轨迹加收入溢出，已饱和到边界")
                    balance = Int64.max
                } else {
                    balance = next
                }
            }
            let date = calendar.date(byAdding: .day, value: offset, to: reference) ?? reference
            let point = CashFlowPoint(date: date, balanceMinor: balance)
            points.append(point)
            if point.balanceMinor < minimum.balanceMinor { minimum = point }
            if breachDate == nil, let buffer = bufferMinor, point.balanceMinor < buffer {
                breachDate = point.date
            }
        }

        return CashFlowTimeline(
            points: points,
            minimum: minimum,
            endBalanceMinor: balance,
            bufferMinor: bufferMinor,
            breachDate: breachDate,
            knownObligationsMinor: knownObligations
        )
    }
}

// MARK: - 个人财务画像

public struct PersonalProfile: Sendable {
    public let monthlyIncomeMinor: Int64?
    public let monthlyFixedMinor: Int64
    public let monthlyAverageExpenseMinor: Int64?
    /// 储蓄率（月结余 / 月收入）
    public let savingsRatePercent: Double?
    public let dailyPaceMinor: Int64
    /// 周末日均 / 工作日日均（>1 表示周末花得多）
    public let weekendIntensity: Double?
    /// 发薪后 7 天消费占全月比例
    public let postPayday7dSharePercent: Double?
    public let topMerchants: [ProfileMerchant]
    public let sufficiency: String
    /// 确定性行为洞察（每条可解释、有数字）
    public let insights: [String]
}

public struct ProfileMerchant: Hashable, Sendable {
    public let name: String
    public let amountMinor: Int64
    public let count: Int
}

public enum PersonalProfileEngine {
    public static func build(
        transactions: [Transaction],
        merchantNames: [MerchantID: String],
        recurring: [RecurringSeries],
        incomeModel: IncomeModel?,
        lookbackDays: Int = 90,
        reference: Date,
        currency: CurrencyCode,
        timeZone: TimeZone
    ) -> PersonalProfile {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let window = DateInterval(start: reference.addingTimeInterval(-Double(lookbackDays) * 86_400), end: reference)
        let confirmed = transactions.filter {
            $0.countsTowardTotals
                && $0.amount.currency == currency && containsHalfOpen($0.occurredAt, window)
        }
        let expenses = confirmed.filter { $0.type == .expense }
        let expenseDates = expenses.map(\.occurredAt).sorted()
        // 观察窗口（天）。**至少按 1 天算**：首笔账可能是几分钟前才记的，
        // 拿一个不足一天的窗口当分母会把日均消费放大成天文数字——
        // 实测本月共花 ¥169.10，界面上却写「日均消费 ¥25,987.20」（放大了 154 倍）。
        // 下面"月均支出"那条本来就写着"最少 7 天"，日均这里漏了同样的下限。
        let observedDays = expenseDates.first.map { max(1.0, reference.timeIntervalSince($0) / 86_400) } ?? 0
        let sufficiency = observedDays >= 90 ? "D4" : observedDays >= 60 ? "D3" : observedDays >= 14 ? "D2" : "D1"

        // 固定支出（周期序列中位额，**摊到月**：年付订阅不能按全价计入"每月固定"）
        let fixed: Int64 = recurring.filter { $0.currency == currency && $0.kind == .recurringBill }
            .reduce(0) { SafeInt64.adding($0, PersonalModelEngine.monthlyNormalized($1)) }
        let subscriptions: Int64 = recurring.filter { $0.currency == currency && $0.kind == .subscription }
            .reduce(0) { SafeInt64.adding($0, PersonalModelEngine.monthlyNormalized($1)) }

        // 月均支出（按实际观察天数折算，最少 7 天）
        let totalExpense = expenses.reduce(Int64(0)) { $0 + $1.amount.minorUnits }
        let monthsObserved = max(7.0, observedDays) / 30.0
        let monthlyAvg: Int64? = observedDays >= 7 ? Int64((Double(totalExpense) / monthsObserved).rounded()) : nil

        let monthlyIncome = incomeModel?.medianAmountMinor
        var savingsRate: Double?
        if let income = monthlyIncome, income > 0, let avg = monthlyAvg {
            savingsRate = Double(income - avg) / Double(income) * 100
        }

        // 消费节奏（日均）
        let dailyPace = observedDays > 0 ? Int64((Double(totalExpense) / observedDays).rounded()) : 0

        // 周末强度（近 90 天）
        var weekendTotal: Int64 = 0, weekendDays = 0, weekdayTotal: Int64 = 0, weekdayDays = 0
        var dayBuckets: [Date: Int64] = [:]
        for tx in expenses {
            let day = calendar.startOfDay(for: tx.occurredAt)
            dayBuckets[day, default: 0] += tx.amount.minorUnits
        }
        for (day, total) in dayBuckets {
            let weekday = calendar.component(.weekday, from: day)
            if weekday == 1 || weekday == 7 {
                weekendTotal += total; weekendDays += 1
            } else {
                weekdayTotal += total; weekdayDays += 1
            }
        }
        var weekendIntensity: Double?
        if weekendDays >= 2, weekdayDays >= 3 {
            let weekendAvg = Double(weekendTotal) / Double(weekendDays)
            let weekdayAvg = Double(weekdayTotal) / Double(weekdayDays)
            if weekdayAvg > 0 { weekendIntensity = weekendAvg / weekdayAvg }
        }

        // 发薪后 7 天消费占比
        var postPayday: Double?
        if let income = incomeModel {
            let payday = income.nextExpectedAt.addingTimeInterval(-Double(income.medianIntervalDays) * 86_400)
            let windowStart = payday
            let windowEnd = payday.addingTimeInterval(7 * 86_400)
            let inWindow = expenses
                .filter { $0.occurredAt >= windowStart && $0.occurredAt < windowEnd }
                .reduce(Int64(0)) { $0 + $1.amount.minorUnits }
            if totalExpense > 0 {
                postPayday = Double(inWindow) / Double(totalExpense) * 100
            }
        }

        // Top 商户（按金额）
        var byMerchant: [String: (amount: Int64, count: Int)] = [:]
        for tx in expenses {
            guard let mid = tx.merchantID, let name = merchantNames[mid] else { continue }
            let entry = byMerchant[name] ?? (0, 0)
            byMerchant[name] = (entry.amount + tx.amount.minorUnits, entry.count + 1)
        }
        let topMerchants = byMerchant
            .map { ProfileMerchant(name: $0.key, amountMinor: $0.value.amount, count: $0.value.count) }
            .sorted { $0.amountMinor > $1.amountMinor }
            .prefix(3)
            .map { $0 }

        // 洞察（确定性文案，每条带数字）
        var insights: [String] = []
        if fixed > 0 {
            insights.append("固定支出每月约 \(money(fixed))" + (subscriptions > 0 ? "，其中订阅 \(money(subscriptions))" : ""))
        }
        if let weekendIntensity, weekendIntensity >= 1.3 {
            insights.append(String(format: "周末日均消费是工作日的 %.1f 倍", weekendIntensity))
        }
        if let postPayday, postPayday >= 50 {
            insights.append(String(format: "发薪后 7 天花掉了当月 %.0f%% 的支出", postPayday))
        }
        if let savingsRate {
            insights.append(String(format: "近 %d 天储蓄率约 %.0f%%", lookbackDays, savingsRate))
        }
        if let top = topMerchants.first, top.count >= 3 {
            insights.append("最大商户：\(top.name) \(money(top.amountMinor))（\(top.count) 笔）")
        }
        if insights.isEmpty {
            insights.append("数据还在积累，画像会随记账逐渐清晰")
        }

        return PersonalProfile(
            monthlyIncomeMinor: monthlyIncome,
            monthlyFixedMinor: fixed + subscriptions,
            monthlyAverageExpenseMinor: monthlyAvg,
            savingsRatePercent: savingsRate,
            dailyPaceMinor: dailyPace,
            weekendIntensity: weekendIntensity,
            postPayday7dSharePercent: postPayday,
            topMerchants: topMerchants,
            sufficiency: sufficiency,
            insights: insights
        )
    }

}
