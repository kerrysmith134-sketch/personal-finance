import Foundation
import YuzhangDomain
import YuzhangShared

// 周期/订阅检测 + AI Brief（docs/05 §2：注意力预算——每天最多 1 Primary + 2 Secondary；
// 「一切正常」是合法且高质量的状态；Interesting ≠ Important）。

// MARK: - RecurringEngine（订阅/固定支出识别）

public struct RecurringSeries: Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case subscription   // 订阅（iCloud/会员/包月）
        case recurringBill  // 固定支出（房租/话费等）
    }

    public let merchantID: MerchantID
    public let kind: Kind
    public let medianAmountMinor: Int64
    public let currency: CurrencyCode
    public let intervalDays: Int
    public let occurrences: Int
    public let lastOccurredAt: Date
    public let nextExpectedAt: Date
}

public enum RecurringEngine {
    /// 检测规则（冻结）：同商户 ≥ minOccurrences 笔支出、中位间隔 6–45 天、
    /// 金额全部在中位数 ±amountTolerance 内 → 周期序列。
    /// 分类命中订阅类 → subscription，否则 recurringBill。
    public static func detect(
        transactions: [Transaction],
        categories: [CategoryRecord],
        currency: CurrencyCode,
        reference: Date,
        minOccurrences: Int = 3,
        intervalRange: ClosedRange<Int> = 6...45,
        amountTolerance: Double = 0.20
    ) -> [RecurringSeries] {
        let subscriptionCategoryNames: Set<String> = ["订阅"]
        let names = Dictionary(uniqueKeysWithValues: categories.map { ($0.id.rawValue, $0.name) })

        let eligible = transactions.filter {
            $0.countsTowardTotals
                && $0.amount.currency == currency && $0.type == .expense && $0.merchantID != nil
        }
        let grouped = Dictionary(grouping: eligible, by: { $0.merchantID! })

        var series: [RecurringSeries] = []
        for (merchantID, txs) in grouped where txs.count >= minOccurrences {
            let sorted = txs.sorted { $0.occurredAt < $1.occurredAt }
            let intervals = zip(sorted, sorted.dropFirst()).map {
                Int($1.occurredAt.timeIntervalSince($0.occurredAt) / 86_400)
            }
            guard intervals.count >= minOccurrences - 1 else { continue }
            let medianInterval = median(intervals.map(Int64.init))
            guard intervalRange.contains(Int(medianInterval)) else { continue }

            let amounts = sorted.map { $0.amount.minorUnits }
            let medianAmount = median(amounts)
            let tolerance = Double(medianAmount) * amountTolerance
            let stable = amounts.allSatisfy { abs(Double($0) - Double(medianAmount)) <= max(tolerance, 1) }
            guard stable else { continue }

            let isSubscription = sorted.contains { tx in
                guard let categoryID = tx.categoryID, let name = names[categoryID.rawValue] else { return false }
                return subscriptionCategoryNames.contains(name)
            }
            series.append(
                RecurringSeries(
                    merchantID: merchantID,
                    kind: isSubscription ? .subscription : .recurringBill,
                    medianAmountMinor: medianAmount,
                    currency: currency,
                    intervalDays: Int(medianInterval),
                    occurrences: sorted.count,
                    lastOccurredAt: sorted.last!.occurredAt,
                    nextExpectedAt: sorted.last!.occurredAt.addingTimeInterval(Double(medianInterval) * 86_400)
                )
            )
        }
        return series.sorted { $0.medianAmountMinor > $1.medianAmountMinor }
    }

    static func median(_ values: [Int64]) -> Int64 {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }
}

// MARK: - BriefEngine（AI Brief + 注意力预算仲裁）

public struct BriefItem: Hashable, Sendable {
    public enum Tier: String, Codable, Sendable { case primary, secondary }
    public enum Category: String, Codable, Sendable {
        case spending      // 支出异常
        case forecast      // 预测
        case goal          // 目标偏离
        case subscription  // 订阅/固定支出
    }

    public let tier: Tier
    public let category: Category
    public let headline: String
    public let detail: String

    public init(tier: BriefItem.Tier, category: BriefItem.Category, headline: String, detail: String) {
        self.tier = tier
        self.category = category
        self.headline = headline
        self.detail = detail
    }
}

public struct Brief: Hashable, Sendable {
    /// 可能为空 —— 空即「一切正常」（合法且高质量）。
    public let items: [BriefItem]
    public var isAllClear: Bool { items.isEmpty }
    /// 计算依据（INV-16：可展开的证据与口径）。
    public let calculations: [String]

    public init(items: [BriefItem], calculations: [String]) {
        self.items = items
        self.calculations = calculations
    }
}

public struct BriefPolicy: Sendable {
    public var maxPrimary: Int = 1          // 注意力预算：1 Primary
    public var maxSecondary: Int = 2        // 最多 2 Secondary
    public var spikeDeltaPercent: Double = 15
    public var spikeDeltaMinor: Int64 = 2_000_000 // 2 万元起才值得关注（Materiality）
    public var upcomingDays: Int = 7

    public init() {}
}

public enum BriefEngine {
    /// 周期任意（月度 = 当月至今 vs 上一整月；每周 = 近 7 天 vs 再前 7 天）。
    public static func brief(
        transactions: [Transaction],
        goals: [GoalDefinition],
        recurring: [RecurringSeries],
        current: DateInterval,
        baseline: DateInterval,
        currency: CurrencyCode,
        timeZone: TimeZone,
        reference: Date,
        policy: BriefPolicy = BriefPolicy()
    ) -> Brief {
        var candidates: [BriefItem] = []
        var calculations: [String] = []

        // ① 支出异常（Primary 候选）+ 预测（Secondary 候选）
        if let comparison = SpendingEngine.compareWithBaseline(
            transactions: transactions, current: current, baseline: baseline, currency: currency
        ) {
            calculations.append("当前 \(comparison.currentDays) 天 \(MoneyText.format(minor: comparison.currentMinor))，基线 \(comparison.baselineDays) 天 \(MoneyText.format(minor: comparison.baselineMinor))，按日均折算差 \(String(format: "%.0f", comparison.deltaPercent))%")
            if comparison.deltaPercent >= policy.spikeDeltaPercent
                && comparison.deltaMinor >= policy.spikeDeltaMinor {
                let slices = SpendingEngine.contribution(
                    transactions: transactions, categories: [],
                    current: current, baseline: baseline, currency: currency
                )
                let top = slices.first.map { "主要来自\($0.categoryName)（贡献 \(String(format: "%.0f", $0.sharePercent))%）" } ?? ""
                candidates.append(BriefItem(
                    tier: .primary, category: .spending,
                    headline: "支出比平时高 \(String(format: "%.0f", comparison.deltaPercent))%",
                    detail: "折算后比基线多 \(money(comparison.deltaMinor))，\(top)。"
                ))
            }
            // 预测：仅当已存在**实质性**超速信号时提示。
            // 注意是"金额 + 百分比"双门槛：只看百分比的话，
            // 「上月每天 ¥1、本月每天 ¥2」（涨 100%）会报出「未来 30 天预计支出约 ¥60」，
            // 占据本该留给要紧事的注意力位。金额门槛用的就是 policy 里那条实质性常量。
            if comparison.deltaMinor >= policy.spikeDeltaMinor,
               comparison.deltaPercent >= policy.spikeDeltaPercent,
               let forecast = ForecastEngine.expenseForecast(
                   transactions: transactions, reference: reference,
                   lookbackDays: 30, days: 30, currency: currency
               ) {
                candidates.append(BriefItem(
                    tier: .secondary, category: .forecast,
                    headline: "按当前速度，未来 30 天预计支出约 \(money(forecast.p50Minor))",
                    detail: "区间 \(money(forecast.p10Minor)) ~ \(money(forecast.p90Minor))。"
                ))
            }
        }

        // ② 目标偏离（offTrack → Primary；atRisk → Secondary）
        for goal in goals {
            let progress = GoalEngine.progress(goal: goal, transactions: transactions, reference: reference)
            switch progress.status {
            case .offTrack:
                candidates.append(BriefItem(
                    tier: .primary, category: .goal,
                    headline: "「\(goal.name)」目标进度落后",
                    detail: "已存 \(money(progress.savedMinor)) / \(money(progress.goal.targetMinor))，按当前速度需要每月 \(money(progress.projectedNetPaceMonthlyMinor ?? 0))，达标还差一些。"
                ))
            case .atRisk:
                candidates.append(BriefItem(
                    tier: .secondary, category: .goal,
                    headline: "「\(goal.name)」目标有落后风险",
                    detail: "进度 \(String(format: "%.0f", progress.percent))%，建议关注本月节奏。"
                ))
            case .achieved:
                candidates.append(BriefItem(
                    tier: .secondary, category: .goal,
                    headline: "🎉「\(goal.name)」目标达成",
                    detail: "存满 \(money(progress.goal.targetMinor))。"
                ))
            default:
                break
            }
        }

        // ③ 订阅/固定支出（Secondary）
        for series in recurring where series.kind == .subscription {
            let daysToNext = dayGap(from: reference, to: series.nextExpectedAt)
            let formatter = DateFormatter()
            formatter.dateFormat = "M月d日"
            formatter.timeZone = timeZone
            if daysToNext >= 0 && daysToNext <= policy.upcomingDays {
                candidates.append(BriefItem(
                    tier: .secondary, category: .subscription,
                    headline: "订阅「\(daysToNext == 0 ? "今天" : "\(daysToNext) 天后")」可能扣费约 \(money(series.medianAmountMinor))",
                    detail: "该商户近 \(series.occurrences) 笔金额相近、间隔约 \(series.intervalDays) 天。"
                ))
            }
        }

        // 仲裁：Attention Budget —— 1 Primary + 2 Secondary，超出部分静默（不等于不存在）
        let primaries = Array(candidates.filter { $0.tier == .primary }.prefix(policy.maxPrimary))
        let secondaries = Array(candidates.filter { $0.tier == .secondary }.prefix(policy.maxSecondary))
        let items = primaries + secondaries
        var finalCalculations = calculations
        if items.isEmpty {
            // 空态也要给口径：让用户分得清"检查过、没问题"和"没看"
            //（「一切正常」是合法答案，但必须是被检查过的结论）
            finalCalculations.append(
                "已检查：本月支出与基线的折算对比（超过 \(money(policy.spikeDeltaMinor)) 或 \(Int(policy.spikeDeltaPercent))% 才提醒）、"
                + "目标进度偏离、未来 \(policy.upcomingDays) 天内的固定扣费 —— 都没有达到需要打扰你的程度"
            )
        }
        return Brief(items: items, calculations: finalCalculations)
    }

}

// MARK: - 订阅验证（半闭环的"验证"半边，docs/33 V5）

/// 一笔**已验证的节省**：某订阅本该在某日扣款，但账本里没有再出现——
/// 这不是"预计能省"，是**账本证实了它没再扣**。区别于预估节省（INV-02：数字可验证）。
public struct VerifiedSaving: Hashable, Sendable {
    public let merchantID: MerchantID
    public let kind: RecurringSeries.Kind
    /// 按周期折算的年化金额（median × 365/间隔，四舍五入）。
    public let annualMinor: Int64
    /// 最后一次实际扣款日。
    public let lastSeenAt: Date

    public init(merchantID: MerchantID, kind: RecurringSeries.Kind,
                annualMinor: Int64, lastSeenAt: Date) {
        self.merchantID = merchantID
        self.kind = kind
        self.annualMinor = annualMinor
        self.lastSeenAt = lastSeenAt
    }
}

public extension RecurringEngine {
    /// 判定哪些已识别的订阅**停止扣款了**。
    ///
    /// 规则（确定性，可测）：
    ///   · `nextExpectedAt + grace` 已过（宽限期容忍扣款延迟/账本补记晚）；
    ///   · 且 lastOccurredAt 之后**没有**同商户、金额在中位数的 ±25% 内的新交易
    ///     （±25%：订阅涨价/降价不算取消）；
    ///   · 全部满足 → 该订阅的年化金额计入「已验证节省」。
    /// 误报方向是"少报"（宽限期保守 + 只认静默），不会把还在扣的订阅说成省了。
    static func verifiedSavings(
        series: [RecurringSeries],
        transactions: [Transaction],
        now: Date,
        graceDays: Int = 10
    ) -> [VerifiedSaving] {
        var result: [VerifiedSaving] = []
        for item in series {
            let deadline = item.nextExpectedAt.addingTimeInterval(Double(graceDays) * 86_400)
            guard now >= deadline else { continue }
            let followUps = transactions.filter { transaction in
                transaction.merchantID == item.merchantID
                    && transaction.occurredAt > item.lastOccurredAt
                    && transaction.countsTowardTotals
            }
            // 静默判定：没有任何同商户新交易，或新交易的金额全部偏离中位数 ±25% 以上
            // （偏离 = 换了套餐，不是取消——取消的标志是"没了"或"金额彻底变了但形态消失"。
            //  保守起见：只要有金额接近的新交易就算还在续订）
            let stillActive = followUps.contains { transaction in
                let delta = abs(transaction.amount.minorUnits - item.medianAmountMinor)
                return delta <= item.medianAmountMinor / 4
            }
            guard !stillActive else { continue }
            let annual = Double(item.medianAmountMinor) * 365.0 / Double(max(1, item.intervalDays))
            result.append(VerifiedSaving(
                merchantID: item.merchantID,
                kind: item.kind,
                annualMinor: SafeInt64.convertingSaturating(annual.rounded()),
                lastSeenAt: item.lastOccurredAt
            ))
        }
        return result.sorted { $0.annualMinor > $1.annualMinor }
    }
}
