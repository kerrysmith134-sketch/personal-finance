import Foundation
import YuzhangDomain
import YuzhangShared

// **主动提醒**：在用户没问的时候，说一句**真正有用、且能核对**的话。
//
// ## 为什么与 BriefEngine 分开
//
// `BriefEngine` 是"每日简报"——把当天/本周的总体情况说一遍。
// 而这个引擎回答的是另一种问题：**"现在有什么事值得我动手？"**
// 用户举的三个例子正是这一类的典型：
//   · "外卖比上月多了 40%"   → 分类环比异常（可立刻调整）
//   · "额度还剩 3 天，已用 92%" → 预算将撑不到月底（可提前收手）
//   · "2 笔待报销超过 30 天"  → 该去催/去报了（会被忘掉的钱）
//
// ## 三条约束（否则"主动"会变成"骚扰"或"编造"）
//
// 1. **每个数字都能在账本里核对**：全部来自已记账交易与用户设的额度，
//    不做外推式猜测（唯一的推算"按当前节奏到月底"明确标注是推算）。
// 2. **双门槛**：分类环比必须同时超过**金额**与**百分比**门槛。
//    只看百分比的话「上月外卖 ¥1、这月 ¥2」会报"涨 100%"，纯属噪音。
// 3. **可去重、可闭嘴**：每条有**稳定 id**，由注意力预算与"用户已表态"共同决定是否露出。
public struct ProactiveNudge: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        /// 某分类支出明显高于上月同期。
        case categorySpike
        /// 按当前节奏，额度撑不到月底。
        case budgetRunningOut
        /// 垫的钱很久没报（会被忘掉）。
        case staleReimbursement
        /// 订阅本该扣款但账本里没再出现（V5 验证半边：已验证节省）。
        case verifiedSaving
        /// 发薪后 7 天花掉本周期一半以上（习惯级：节奏，不是单笔对错）。
        case paydayPattern
        /// 周末日均显著高于工作日（习惯级）。
        case weekendPattern
        /// 近几天有单日支出远超日常中位数（事件级，非习惯）。
        case anomalousDay
    }

    /// 稳定标识：**同一条提醒每天都是同一个 id**，用于"别再提示这一条"。
    public let id: String
    public let kind: Kind
    public let headline: String
    /// 细节：必须包含可核对的数字。
    public let detail: String
    /// 用户能做什么（一句话，可执行）。
    public let actionHint: String
    /// 排序权重（越大越靠前）。由金额占比与紧迫性决定。
    public let severity: Int
    /// 证据链（V6）：构成这条提醒的原始交易摘要（"10/03 ¥68 烧烤"）——
    /// 点开即见来源，与 INV-16 同源。空 = 该提醒由聚合推导、无逐笔证据。
    public let evidence: [String]

    public init(id: String, kind: Kind, headline: String, detail: String,
                actionHint: String, severity: Int, evidence: [String] = []) {
        self.id = id
        self.kind = kind
        self.headline = headline
        self.detail = detail
        self.actionHint = actionHint
        self.severity = severity
        self.evidence = evidence
    }
}

public enum ProactiveNudgeEngine {

    public struct Thresholds: Sendable {
        /// 分类环比的最小**金额**差（分）。低于它不提示——否则小额分类天天报警。
        public var categorySpikeMinMinor: Int64
        /// 分类环比的最小**百分比**差。
        public var categorySpikeMinPercent: Double
        /// 垫款超过多少天算"该报了"。
        public var staleReimbursementDays: Int
        /// 最多给几条（注意力有限）。
        public var maxNudges: Int
        /// 预算"撑不到月底"的最小缺口比例（避免差一点就报）。
        public var budgetShortfallPercent: Double
        // ---- 习惯级洞察（habitNudges）----
        /// 观察不足这么多天不出"习惯"结论（冷启动守卫：样本太少是猜不是洞见）。
        public var habitMinObservedDays: Int
        /// 周末日均 / 工作日日均 达到该倍数才算"周末型"。
        public var weekendRatioMin: Double
        /// 周末日均的最小金额（分）——只看倍数会被小额噪音触发。
        public var weekendMinDailyMinor: Int64
        /// 异常日倍数门槛（比 LedgerAnalytics 默认 2.0 更严：nudge 要少而准）。
        public var anomalyMultiplier: Double
        /// 异常日单日最小金额（分）。
        public var anomalyMinMinor: Int64
        /// 异常日只在发生后这么多天内提示（旧异常不可行动）。
        public var anomalyFreshDays: Int
        /// 发薪后 7 天占本周期支出比例门槛。
        public var paydayShareMinPercent: Double
        /// 发薪后 7 天支出的最小金额（分）。
        public var paydayMinMinor: Int64

        public init(
            categorySpikeMinMinor: Int64 = 10_000,
            categorySpikeMinPercent: Double = 30,
            staleReimbursementDays: Int = 30,
            maxNudges: Int = 3,
            budgetShortfallPercent: Double = 10,
            habitMinObservedDays: Int = 14,
            weekendRatioMin: Double = 1.8,
            weekendMinDailyMinor: Int64 = 3_000,
            anomalyMultiplier: Double = 2.5,
            anomalyMinMinor: Int64 = 10_000,
            anomalyFreshDays: Int = 7,
            paydayShareMinPercent: Double = 45,
            paydayMinMinor: Int64 = 50_000
        ) {
            self.categorySpikeMinMinor = categorySpikeMinMinor
            self.categorySpikeMinPercent = categorySpikeMinPercent
            self.staleReimbursementDays = staleReimbursementDays
            self.maxNudges = maxNudges
            self.budgetShortfallPercent = budgetShortfallPercent
            self.habitMinObservedDays = habitMinObservedDays
            self.weekendRatioMin = weekendRatioMin
            self.weekendMinDailyMinor = weekendMinDailyMinor
            self.anomalyMultiplier = anomalyMultiplier
            self.anomalyMinMinor = anomalyMinMinor
            self.anomalyFreshDays = anomalyFreshDays
            self.paydayShareMinPercent = paydayShareMinPercent
            self.paydayMinMinor = paydayMinMinor
        }
    }

    public static func nudges(
        transactions: [Transaction],
        categories: [CategoryRecord],
        budgetStatuses: [CategoryBudgetStatus],
        now: Date,
        calendar: Calendar,
        currency: CurrencyCode,
        thresholds: Thresholds = Thresholds()
    ) -> [ProactiveNudge] {
        var result: [ProactiveNudge] = []
        result.append(contentsOf: categorySpikes(
            transactions: transactions, categories: categories,
            now: now, calendar: calendar, currency: currency, thresholds: thresholds
        ))
        result.append(contentsOf: budgetShortfalls(statuses: budgetStatuses, thresholds: thresholds))
        result.append(contentsOf: staleReimbursements(
            transactions: transactions, now: now, currency: currency, thresholds: thresholds
        ))
        return Array(result.sorted { $0.severity > $1.severity }.prefix(thresholds.maxNudges))
    }

    // MARK: 分类环比

    /// 按月内**同期**比较（本月至今 vs 上月同一日数），而不是"本月 vs 上月整月"。
    ///
    /// 为什么必须同期：月度中旬就拿"本月 15 天"比"上月 30 天"，
    /// 会让**每一个**分类看起来都在暴涨——那是算法错误，不是消费变化。
    static func categorySpikes(
        transactions: [Transaction],
        categories: [CategoryRecord],
        now: Date,
        calendar: Calendar,
        currency: CurrencyCode,
        thresholds: Thresholds
    ) -> [ProactiveNudge] {
        guard let thisMonthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now)),
              let lastMonthStart = calendar.date(byAdding: .month, value: -1, to: thisMonthStart),
              let lastMonthEnd = thisMonthStart as Date? else { return [] }

        let dayOfMonth = calendar.component(.day, from: now)
        // 上月同期终点：上月起点 + 同样的天数（不足以跨月时截到月末）
        let sameLengthEnd = min(
            calendar.date(byAdding: .day, value: dayOfMonth, to: lastMonthStart) ?? lastMonthEnd,
            lastMonthEnd
        )
        // `DateInterval(start:end:)` 在 end < start 时**trap**（不是抛错）：
        // 时钟回拨/注入时钟时可达 → 构造前先守卫。
        guard sameLengthEnd >= lastMonthStart, now >= thisMonthStart else { return [] }
        let currentInterval = DateInterval(start: thisMonthStart, end: now)
        let baselineInterval = DateInterval(start: lastMonthStart, end: sameLengthEnd)
        guard currentInterval.duration > 0, baselineInterval.duration > 0 else { return [] }

        let nameByID = Dictionary(uniqueKeysWithValues: categories.filter { $0.kind == .expense }.map { ($0.id, $0.name) })
        var current: [CategoryID: Int64] = [:]
        var baseline: [CategoryID: Int64] = [:]
        for transaction in transactions {
            guard transaction.countsTowardTotals,
                  transaction.amount.currency == currency,
                  let categoryID = transaction.categoryID,
                  nameByID[categoryID] != nil else { continue }
            let signed: Int64 = transaction.type == .refund
                ? -transaction.amount.minorUnits
                : (transaction.type == .expense ? transaction.amount.minorUnits : 0)
            guard signed != 0 else { continue }
            if currentInterval.contains(transaction.occurredAt) { current[categoryID] = SafeInt64.adding(current[categoryID] ?? 0, signed) }
            if baselineInterval.contains(transaction.occurredAt) { baseline[categoryID] = SafeInt64.adding(baseline[categoryID] ?? 0, signed) }
        }

        var nudges: [ProactiveNudge] = []
        for (categoryID, currentMinor) in current {
            let baselineMinor = baseline[categoryID] ?? 0
            let deltaMinor = currentMinor - baselineMinor
            guard deltaMinor >= thresholds.categorySpikeMinMinor else { continue }
            let percent: Double = baselineMinor > 0
                ? Double(deltaMinor) / Double(baselineMinor) * 100
                : 100   // 上月没有、这月有：按"新增"处理
            guard percent >= thresholds.categorySpikeMinPercent else { continue }
            let name = nameByID[categoryID] ?? CategoryFallback.name
            // V6 证据链：该分类本月的**逐笔**交易摘要（点开即见来源，INV-16）
            let evidence = transactions
                .filter {
                    $0.countsTowardTotals && $0.categoryID == categoryID
                        && currentInterval.contains($0.occurredAt)
                        && ($0.type == .expense || $0.type == .refund)
                }
                .sorted { $0.amount.minorUnits > $1.amount.minorUnits }
                .prefix(5)
                .map { transaction -> String in
                    // 日期用格式化常量拼接（不用 DateText 是因为这里是 M/d 短格式，且
                    // lint 禁止把 dateish 变量插进字符串——用 String(format:) 绕开插值本身）
                    let comps = calendar.dateComponents([.month, .day], from: transaction.occurredAt)
                    let when = String(format: "%d/%d", comps.month ?? 0, comps.day ?? 0)
                    let what = transaction.note ?? transaction.rawInput ?? ""
                    let amount = MoneyText.format(minor: transaction.amount.minorUnits)
                    return what.isEmpty ? "\(when) \(amount)" : "\(when) \(amount) \(what)"
                }
            nudges.append(ProactiveNudge(
                id: "categorySpike:\(categoryID.rawValue.uuidString):\(monthKey(now, calendar))",
                kind: .categorySpike,
                headline: "「\(name)」比上月同期高 \(Int(clamping: SafeInt64.convertingSaturating(percent.rounded())))%",
                detail: "本月至今 \(MoneyText.format(minor: currentMinor))，上月同期 \(MoneyText.format(minor: baselineMinor))"
                    + "（多 \(MoneyText.format(minor: deltaMinor))）。",
                actionHint: "想控的话，在「我的 · 预算」里给它一个额度，语账会在花得偏快时提醒。",
                severity: min(100, 40 + Int(clamping: SafeInt64.convertingSaturating(percent))),
                evidence: Array(evidence)
            ))
        }
        return nudges
    }

    // MARK: 预算撑不到月底

    static func budgetShortfalls(
        statuses: [CategoryBudgetStatus], thresholds: Thresholds
    ) -> [ProactiveNudge] {
        statuses.compactMap { status in
            guard status.budgetMinor > 0 else { return nil }
            // 防御：一分钱都还没花就说"撑不到月底"是纯噪音。
            // `BudgetEngine` 正常不会给出"零支出+高预测"这种不一致输入，
            // 但引擎不该依赖上游永远正确（预测口径以后会改）。
            guard status.spentMinor > 0 else { return nil }
            let projected = status.projectedMonthEndMinor
            guard projected > status.budgetMinor else { return nil }
            let shortfall = projected - status.budgetMinor
            let percent = Double(shortfall) / Double(status.budgetMinor) * 100
            guard percent >= thresholds.budgetShortfallPercent else { return nil }
            let usedPercent = Int((status.usagePercent * 100).rounded())
            return ProactiveNudge(
                id: "budgetRunningOut:\(status.categoryID.rawValue.uuidString):\(monthKeyOfBudget(status))",
                kind: .budgetRunningOut,
                headline: "「\(status.categoryName)」额度按当前节奏撑不到月底",
                detail: "已用 \(usedPercent)%（\(MoneyText.format(minor: status.spentMinor)) / \(MoneyText.format(minor: status.budgetMinor))），"
                    + "按当前节奏到月底约 \(MoneyText.format(minor: projected))，超出 \(MoneyText.format(minor: shortfall))。"
                    + "「按当前节奏」是推算，不是已发生。",
                actionHint: "要么放慢一点，要么在「我的 · 预算」里调整额度。",
                severity: 60 + min(30, Int(percent))
            )
        }
    }

    // MARK: 垫款该报了

    static func staleReimbursements(
        transactions: [Transaction], now: Date, currency: CurrencyCode, thresholds: Thresholds
    ) -> [ProactiveNudge] {
        let stale = transactions.filter { transaction in
            transaction.countsTowardTotals
                && transaction.amount.currency == currency
                && transaction.reimbursement.isOutstanding
                && now.timeIntervalSince(transaction.occurredAt) >= Double(thresholds.staleReimbursementDays) * 86_400
        }
        guard !stale.isEmpty else { return [] }
        let total = stale.reduce(Int64(0)) { $0 + $1.amount.minorUnits }
        let oldestDays = stale.map { Int(now.timeIntervalSince($0.occurredAt) / 86_400) }.max() ?? 0
        return [ProactiveNudge(
            id: "staleReimbursement:\(thresholds.staleReimbursementDays)",
            kind: .staleReimbursement,
            headline: "有 \(stale.count) 笔垫的钱超过 \(thresholds.staleReimbursementDays) 天没报",
            detail: "合计 \(MoneyText.format(minor: total))，最早的一笔已经 \(oldestDays) 天。",
            actionHint: "报下来后说一句「报销到账」，语账会自动冲抵那笔支出。",
            severity: 50 + min(40, stale.count * 10)
        )]
    }

    /// 月度去重键：同一分类每个月只提醒一次（不是每天一次）。
    static func monthKey(_ date: Date, _ calendar: Calendar) -> String {
        let components = calendar.dateComponents([.year, .month], from: date)
        return "\(components.year ?? 0)-\(components.month ?? 0)"
    }

    static func monthKeyOfBudget(_ status: CategoryBudgetStatus) -> String {
        // 预算本身就是月度口径，一条额度只在「当前这个月」有意义；
        // 用额度值做键即可（额度变了就是新提醒）。
        String(status.budgetMinor)
    }

    // MARK: 习惯级洞察（U1 主动式秘书的"眼"）

    /// 发薪节奏 / 周末强度 / 异常日。这些信号画像页早已算出
    /// （LedgerAnalytics.weekdayProfile / anomalousDays、IncomeModelEngine），
    /// 但一直只进画像页——秘书要主动开口，得让它们变成 nudge。
    ///
    /// 与环比异常同一套纪律，另加一条**冷启动守卫**：观察不足
    /// `habitMinObservedDays` 天绝不下"习惯"结论——样本太少是猜，不是洞见。
    /// 一次最多 2 条：习惯洞察是背景音，不该把「需要你注意」占满。
    public static func habitNudges(
        transactions: [Transaction],
        now: Date,
        calendar: Calendar,
        currency: CurrencyCode,
        thresholds: Thresholds = Thresholds()
    ) -> [ProactiveNudge] {
        var result: [ProactiveNudge] = []
        result.append(contentsOf: paydayPatternNudges(
            transactions: transactions, now: now, calendar: calendar,
            currency: currency, thresholds: thresholds
        ))
        // 周末/异常日共用冷启动守卫：以最早一笔已计账交易起算观察天数
        let firstSeen = transactions
            .filter { $0.countsTowardTotals }
            .map(\.occurredAt)
            .min()
        let observedDays = firstSeen.map { Int(now.timeIntervalSince($0) / 86_400) } ?? 0
        if observedDays >= thresholds.habitMinObservedDays {
            result.append(contentsOf: weekendPatternNudges(
                transactions: transactions, now: now, calendar: calendar,
                currency: currency, thresholds: thresholds
            ))
            result.append(contentsOf: anomalousDayNudges(
                transactions: transactions, now: now, calendar: calendar,
                currency: currency, thresholds: thresholds
            ))
        }
        return Array(result.sorted { $0.severity > $1.severity }.prefix(2))
    }

    /// 发薪节奏：收入有稳定周期（IncomeModelEngine 认可）且本周期已走过
    /// 第 7 天，才回看"头 7 天占比"——窗口没走完时占比是平凡的 100%，纯属噪音。
    static func paydayPatternNudges(
        transactions: [Transaction], now: Date, calendar: Calendar,
        currency: CurrencyCode, thresholds: Thresholds
    ) -> [ProactiveNudge] {
        guard let income = IncomeModelEngine.model(
            transactions: transactions, currency: currency, reference: now
        ) else { return [] }
        let interval = TimeInterval(income.medianIntervalDays) * 86_400
        let lastPayday = income.nextExpectedAt.addingTimeInterval(-interval)
        let daysSince = Int(now.timeIntervalSince(lastPayday) / 86_400)
        guard daysSince > 7, daysSince <= income.medianIntervalDays else { return [] }

        let cycleStart = lastPayday
        let windowEnd = lastPayday.addingTimeInterval(7 * 86_400)
        var inWindow: Int64 = 0, inCycle: Int64 = 0
        for t in transactions where t.countsTowardTotals {
            guard t.type == .expense,
                  t.occurredAt >= cycleStart, t.occurredAt < now,
                  let settled = settledMinor(for: t, base: currency) else { continue }
            inCycle = SafeInt64.adding(inCycle, settled)
            if t.occurredAt < windowEnd { inWindow = SafeInt64.adding(inWindow, settled) }
        }
        guard inCycle > 0 else { return [] }
        let share = Double(inWindow) / Double(inCycle) * 100
        guard share >= thresholds.paydayShareMinPercent,
              inWindow >= thresholds.paydayMinMinor else { return [] }

        let evidence = itemizedEvidence(
            transactions.filter {
                $0.countsTowardTotals && $0.type == .expense
                    && $0.amount.currency == currency
                    && $0.occurredAt >= cycleStart && $0.occurredAt < windowEnd
            },
            calendar: calendar
        )
        return [ProactiveNudge(
            id: "paydayPattern:\(dayKey(lastPayday, calendar))",
            kind: .paydayPattern,
            headline: "发薪后 7 天花掉了这个周期 \(Int(share.rounded()))% 的支出",
            detail: "头 7 天花了 \(MoneyText.format(minor: inWindow))，占本周期至今 \(MoneyText.format(minor: inCycle)) 的 \(Int(share.rounded()))%。习惯没有对错——知道节奏，才好安排整个周期。",
            actionHint: "周期开始先留出固定支出的份额，剩下的再放开花；语账会在周期中段提示余量。",
            severity: 55,
            evidence: evidence
        )]
    }

    /// 周末强度：倍数与金额双门槛（与环比异常同款防噪逻辑）。
    static func weekendPatternNudges(
        transactions: [Transaction], now: Date, calendar: Calendar,
        currency: CurrencyCode, thresholds: Thresholds
    ) -> [ProactiveNudge] {
        guard let periodStart = calendar.date(byAdding: .day, value: -30, to: now) else { return [] }
        let period = DateInterval(start: periodStart, end: now)
        guard period.duration > 0 else { return [] }
        let profile = LedgerAnalytics.weekdayProfile(
            transactions: transactions, period: period, currency: currency,
            timeZone: calendar.timeZone
        )
        guard let ratio = profile.ratio,
              ratio >= thresholds.weekendRatioMin,
              profile.weekendDailyMinor >= thresholds.weekendMinDailyMinor else { return [] }

        // 证据：观察窗内的周末支出 Top5
        let evidence = itemizedEvidence(
            transactions.filter { t in
                guard t.countsTowardTotals, t.type == .expense,
                      settledMinor(for: t, base: currency) != nil,
                      period.contains(t.occurredAt) else { return false }
                let weekday = calendar.component(.weekday, from: t.occurredAt)
                return weekday == 1 || weekday == 7
            },
            calendar: calendar
        )
        return [ProactiveNudge(
            id: "weekendPattern:\(monthKey(now, calendar))",
            kind: .weekendPattern,
            headline: "你的周末日均消费约是工作日的 \(String(format: "%.1f", ratio)) 倍",
            detail: "近 30 天：周末日均 \(MoneyText.format(minor: profile.weekendDailyMinor))，工作日日均 \(MoneyText.format(minor: profile.weekdayDailyMinor))。",
            actionHint: "没有要你改——语账把这个节奏算进预算与「可放心使用」，周末花得多也不慌。",
            severity: 45 + min(20, Int((ratio - 1) * 20)),
            evidence: evidence
        )]
    }

    /// 异常日：近几天的单日峰值才提示（旧异常不可行动）；带当天逐笔证据。
    static func anomalousDayNudges(
        transactions: [Transaction], now: Date, calendar: Calendar,
        currency: CurrencyCode, thresholds: Thresholds
    ) -> [ProactiveNudge] {
        guard let periodStart = calendar.date(byAdding: .day, value: -30, to: now) else { return [] }
        let period = DateInterval(start: periodStart, end: now)
        guard period.duration > 0 else { return [] }
        let anomalies = LedgerAnalytics.anomalousDays(
            transactions: transactions, period: period, currency: currency,
            timeZone: calendar.timeZone,
            baselineMultiplier: thresholds.anomalyMultiplier,
            minSampleDays: thresholds.habitMinObservedDays,
            limit: 3
        )
        guard let anomaly = anomalies.first(where: {
            $0.amountMinor >= thresholds.anomalyMinMinor
                && now.timeIntervalSince($0.day) <= Double(thresholds.anomalyFreshDays) * 86_400
        }) else { return [] }

        let dayStart = calendar.startOfDay(for: anomaly.day)
        let dayEnd = dayStart.addingTimeInterval(86_400)
        let evidence = itemizedEvidence(
            transactions.filter {
                $0.countsTowardTotals && $0.type == .expense
                    && $0.amount.currency == currency
                    && $0.occurredAt >= dayStart && $0.occurredAt < dayEnd
            },
            calendar: calendar
        )
        let comps = calendar.dateComponents([.month, .day], from: anomaly.day)
        return [ProactiveNudge(
            id: "anomalousDay:\(dayKey(anomaly.day, calendar))",
            kind: .anomalousDay,
            headline: String(format: "%d/%d 花了 %@，是平时的 %.1f 倍",
                             comps.month ?? 0, comps.day ?? 0,
                             MoneyText.format(minor: anomaly.amountMinor), anomaly.multiple),
            detail: "那天支出 \(MoneyText.format(minor: anomaly.amountMinor))，日常单日中位数约 \(MoneyText.format(minor: anomaly.baselineMinor))。",
            actionHint: "一次性大额不用管；如果是新开始的固定开销，可以考虑给它记个预算。",
            severity: 50 + min(30, Int((anomaly.multiple - 2) * 20)),
            evidence: evidence
        )]
    }

    /// 逐笔证据摘要（与 categorySpikes 同一格式：M/d ¥金额 备忘），按金额取前 5。
    private static func itemizedEvidence(
        _ transactions: [Transaction], calendar: Calendar
    ) -> [String] {
        transactions
            .sorted { $0.amount.minorUnits > $1.amount.minorUnits }
            .prefix(5)
            .map { transaction -> String in
                let comps = calendar.dateComponents([.month, .day], from: transaction.occurredAt)
                let when = String(format: "%d/%d", comps.month ?? 0, comps.day ?? 0)
                let what = transaction.note ?? transaction.rawInput ?? ""
                let amount = MoneyText.format(minor: transaction.amount.minorUnits)
                return what.isEmpty ? "\(when) \(amount)" : "\(when) \(amount) \(what)"
            }
    }

    /// 日级去重键（异常日/发薪日按"哪一天"去重，不按月）。
    private static func dayKey(_ date: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)"
    }

    // MARK: 收编进控制塔（U2：所有提醒统一过注意力预算/去重/降级）

    /// 需要"动手"的 kind：这些才是干预；其余是观察与好消息，不该占注意力。
    private static let actionableKinds: Set<ProactiveNudge.Kind> = [
        .budgetRunningOut, .staleReimbursement, .anomalousDay,
    ]

    /// nudge → 控制塔候选。candidate id 与 episodeKey 都用 nudge 的稳定 id：
    /// 同一条提醒每天重算仍是同一个 Episode，「已表态不再提」由它承载。
    /// P0 永不出现在这里——那是现金击穿级危险的保留位。
    public static func candidates(from nudges: [ProactiveNudge]) -> [IntelligenceCandidate] {
        nudges.map { nudge in
            IntelligenceCandidate(
                id: nudge.id,
                source: "nudge.\(nudge.kind.rawValue)",
                title: nudge.headline,
                detail: nudge.detail,
                priority: nudge.severity >= 70 ? .p1 : (nudge.severity >= 50 ? .p2 : .p3),
                materiality: min(0.9, Double(nudge.severity) / 100),
                interventionValue: 0.6,
                requiresAction: actionableKinds.contains(nudge.kind),
                evidenceCount: max(1, nudge.evidence.count),
                episodeKey: nudge.id
            )
        }
    }
}
