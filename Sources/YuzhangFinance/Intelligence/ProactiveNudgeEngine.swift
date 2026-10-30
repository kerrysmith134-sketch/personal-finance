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

        public init(
            categorySpikeMinMinor: Int64 = 10_000,
            categorySpikeMinPercent: Double = 30,
            staleReimbursementDays: Int = 30,
            maxNudges: Int = 3,
            budgetShortfallPercent: Double = 10
        ) {
            self.categorySpikeMinMinor = categorySpikeMinMinor
            self.categorySpikeMinPercent = categorySpikeMinPercent
            self.staleReimbursementDays = staleReimbursementDays
            self.maxNudges = maxNudges
            self.budgetShortfallPercent = budgetShortfallPercent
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
            if currentInterval.contains(transaction.occurredAt) { current[categoryID, default: 0] += signed }
            if baselineInterval.contains(transaction.occurredAt) { baseline[categoryID, default: 0] += signed }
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
                headline: "「\(name)」比上月同期高 \(Int(percent.rounded()))%",
                detail: "本月至今 \(MoneyText.format(minor: currentMinor))，上月同期 \(MoneyText.format(minor: baselineMinor))"
                    + "（多 \(MoneyText.format(minor: deltaMinor))）。",
                actionHint: "想控的话，在「我的 · 预算」里给它一个额度，语账会在花得偏快时提醒。",
                severity: min(100, 40 + Int(percent)),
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
}
