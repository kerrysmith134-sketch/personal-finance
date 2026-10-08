import Foundation
import YuzhangDomain

// P1 能力 v0（冻结 P1 清单的代码可落地部分）：
// IncomeModel（收入建模）、LifeEventDetector（人生事件检测）、
// AutonomyPolicy（Adaptive Autonomy graduated）、ProactiveEngine（主动干预队列）。

// MARK: - IncomeModel（P1：收入节奏建模 + 可靠性 + 下次发薪预测）

public struct IncomeModel: Hashable, Sendable {
    public enum Reliability: String, Sendable {
        case salary      // 高可靠：间隔稳定、金额稳定
        case semiStable  // 中：间隔稳定金额波动
        case irregular   // 低：不可预测
    }

    public let medianAmountMinor: Int64
    public let currency: CurrencyCode
    public let medianIntervalDays: Int
    public let reliability: Reliability
    public let occurrences: Int
    public let nextExpectedAt: Date
    public let expectedLowMinor: Int64
    public let expectedHighMinor: Int64
}

public enum IncomeModelEngine {
    /// 与 RecurringEngine 同构，作用于 income：≥3 笔、间隔 20–35 天 → 工资节奏。
    /// 金额波动 ≤10% → salary；≤35% → semiStable；否则 irregular。
    public static func model(
        transactions: [Transaction],
        currency: CurrencyCode,
        reference: Date
    ) -> IncomeModel? {
        let incomes = transactions.filter {
            $0.financialStatus == .active && $0.workflowStatus == .confirmed
                && $0.type == .income && $0.amount.currency == currency
        }.sorted { $0.occurredAt < $1.occurredAt }
        guard incomes.count >= 3 else { return nil }

        let intervals = zip(incomes, incomes.dropFirst()).map {
            Int($1.occurredAt.timeIntervalSince($0.occurredAt) / 86_400)
        }
        let medianInterval = RecurringEngine.median(intervals.map(Int64.init))
        guard (20...35).contains(Int(medianInterval)) else { return nil }

        let amounts = incomes.map { $0.amount.minorUnits }
        let medianAmount = RecurringEngine.median(amounts)
        let maxDeviation = amounts.map { abs(Double($0) - Double(medianAmount)) / Double(medianAmount) }.max() ?? 1
        let reliability: IncomeModel.Reliability = maxDeviation <= 0.10 ? .salary : (maxDeviation <= 0.35 ? .semiStable : .irregular)
        guard reliability != .irregular else { return nil } // 不可预测的收入对预测无用，不建模

        let range = reliability == .salary
            ? (medianAmount, medianAmount)
            : (max(0, Int64((Double(medianAmount) * (1 - maxDeviation)).rounded())), Int64((Double(medianAmount) * (1 + maxDeviation)).rounded()))

        return IncomeModel(
            medianAmountMinor: medianAmount,
            currency: currency,
            medianIntervalDays: Int(medianInterval),
            reliability: reliability,
            occurrences: incomes.count,
            nextExpectedAt: incomes.last!.occurredAt.addingTimeInterval(Double(medianInterval) * 86_400),
            expectedLowMinor: range.0,
            expectedHighMinor: range.1
        )
    }
}

// MARK: - LifeEventDetector（P1：人生事件检测）

public struct LifeEvent: Hashable, Sendable {
    public enum Kind: String, Sendable {
        case largeSingleExpense  // 近 6 个月最大单笔级别的支出
        case incomeGap           // 预期发薪未到账（工资节奏中断）
        case spendingRegimeShift // 消费区间切换（本 30 天日均 vs 前 90 天 ±40%）
    }

    public let kind: Kind
    public let occurredAt: Date
    public let headline: String
}

public enum LifeEventDetector {
    public static func detect(
        transactions: [Transaction],
        income: IncomeModel?,
        reference: Date,
        currency: CurrencyCode,
        timeZone: TimeZone
    ) -> [LifeEvent] {
        var events: [LifeEvent] = []
        let confirmed = transactions.filter {
            $0.financialStatus == .active && $0.workflowStatus == .confirmed && $0.amount.currency == currency
        }

        // 大额单笔：> 过去 6 个月支出 P95 且 ≥ 月均支出 20%
        let expenses = confirmed.filter { $0.type == .expense }.map { $0.amount.minorUnits }.sorted()
        if expenses.count >= 10 {
            let p95 = expenses[min(expenses.count - 1, Int(Double(expenses.count) * 0.95))]
            let monthAvg = Double(expenses.reduce(0, +)) / 30.0 * 30.0 / max(1.0, Double(expenses.count)) // 日均×30
            if let biggest = confirmed.filter({ $0.type == .expense }).max(by: { $0.amount.minorUnits < $1.amount.minorUnits }),
               biggest.amount.minorUnits >= p95,
               Double(biggest.amount.minorUnits) >= monthAvg * 0.2 {
                events.append(LifeEvent(
                    kind: .largeSingleExpense, occurredAt: biggest.occurredAt,
                    headline: "一笔 ¥\(fmt(biggest.amount.minorUnits)) 的大额支出（¥\(fmt(p95)) 级别以上）"
                ))
            }
        }

        // 收入断档：工资节奏的下次预期已过 7 天仍未到账
        if let income, income.reliability != .irregular {
            let overdueDays = Int(reference.timeIntervalSince(income.nextExpectedAt) / 86_400)
            if overdueDays > 7 {
                events.append(LifeEvent(
                    kind: .incomeGap, occurredAt: income.nextExpectedAt,
                    headline: "预期收入已 \(overdueDays) 天未到账（节奏约每 \(income.medianIntervalDays) 天）"
                ))
            }
        }

        // 消费区间切换：近 30 天日均 vs 前 90 天日均 ±40%
        let recent = dailyPace(transactions: confirmed.filter { $0.type == .expense },
                               from: reference.addingTimeInterval(-30 * 86_400), to: reference)
        let prior = dailyPace(transactions: confirmed.filter { $0.type == .expense },
                              from: reference.addingTimeInterval(-120 * 86_400), to: reference.addingTimeInterval(-30 * 86_400))
        if prior > 0 {
            let ratio = recent / prior
            if ratio >= 1.4 || ratio <= 0.6 {
                events.append(LifeEvent(
                    kind: .spendingRegimeShift, occurredAt: reference,
                    headline: ratio > 1 ? "近一个月消费节奏显著上升（\(String(format: "%.0f", (ratio - 1) * 100))%）" : "近一个月消费节奏显著下降（\(String(format: "%.0f", (1 - ratio) * 100))%）"
                ))
            }
        }
        return events
    }

    private static func dailyPace(transactions: [Transaction], from: Date, to: Date) -> Double {
        let interval = DateInterval(start: from, end: to)
        let total = transactions.reduce(0.0) { sum, t in
            containsHalfOpen(t.occurredAt, interval) ? sum + Double(t.amount.minorUnits) : sum
        }
        return total / (interval.duration / 86_400)
    }

    static func fmt(_ v: Int64) -> String {
        let amount = Double(v) / 100
        if amount == amount.rounded() { return String(format: "%.0f", amount) }
        return String(format: "%.2f", amount)
    }
}

// MARK: - AutonomyPolicy（Adaptive Autonomy graduated，docs/01 §6）

public enum Capability: String, Codable, Sendable, CaseIterable {
    case categorization   // 分类
    case reminder         // 提醒
    case insight          // 洞察
    case goalSuggestion   // 目标建议
    case budgetChange     // 预算调整
    case transaction      // 记账确认
    case transfer         // 转账
}

public enum AutonomyLevel: String, Codable, Sendable, Comparable {
    case observe, explain, suggest, prepare, confirm, auto, delegate

    public static func < (lhs: AutonomyLevel, rhs: AutonomyLevel) -> Bool {
        order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)!
    }
    static let order: [AutonomyLevel] = [.observe, .explain, .suggest, .prepare, .confirm, .auto, .delegate]
}

public struct AutonomyPolicy: Codable, Sendable {
    /// 冻结默认（docs/01 §6 表）：分类/提醒/洞察 Auto；目标建议 Suggest；预算 Confirm；交易 Confirm；转账 Explicit Confirm。
    public var levels: [Capability: AutonomyLevel] = [
        .categorization: .auto, .reminder: .auto, .insight: .auto,
        .goalSuggestion: .suggest, .budgetChange: .confirm,
        .transaction: .confirm, .transfer: .confirm,
    ]
    /// 升级条件：最近 N 次观察接受率 ≥ acceptThreshold。
    public var windowSize: Int = 20
    public var acceptThreshold: Double = 0.95
    /// 降级是立即的：一次显式纠正 → 降一级（永不自动恢复到降级前）。
    public var policyVersion: String = "autonomy-v1"

    public init() {}

    public func level(for capability: Capability) -> AutonomyLevel {
        levels[capability] ?? .confirm
    }

    /// 滑动窗口评估：接受率达标且样本足够 → 升一级；显式纠正 → 降一级（不加回）。
    public mutating func observe(capability: Capability, accepted: Bool) {
        acceptanceLog.append(accepted)
        if acceptanceLog.count > windowSize { acceptanceLog.removeFirst(acceptanceLog.count - windowSize) }
        guard acceptanceLog.count >= windowSize else { return }
        let rate = Double(acceptanceLog.filter { $0 }.count) / Double(acceptanceLog.count)
        let current = level(for: capability)
        if rate >= acceptThreshold, current < .auto, current != .delegate {
            levels[capability] = AutonomyLevel.order[currentIdx(current) + 1]
            acceptanceLog.removeAll()
        }
        _ = currentIdx(current)
    }

    public mutating func correct(capability: Capability) {
        let current = level(for: capability)
        if current > .observe {
            levels[capability] = AutonomyLevel.order[currentIdx(current) - 1]
        }
        acceptanceLog.removeAll()
    }

    private var acceptanceLog: [Bool] = []

    private func currentIdx(_ level: AutonomyLevel) -> Int {
        AutonomyLevel.order.firstIndex(of: level) ?? 4
    }
}

// MARK: - ProactiveEngine（主动干预队列：Intervention Value + Attention Budget）

public struct Intervention: Hashable, Sendable {
    public enum Channel: String, Sendable { case silent, inAppCard, notification }
    public let headline: String
    public let detail: String
    public let channel: Channel
    /// 四问（Sprint 91）：Why now / Why me / Why this / What can I do —— detail 必须可回答。
    public let whatYouCanDo: String?
}

public enum ProactiveEngine {
    /// App 打开/后台刷新时计算干预队列。推送门槛极高（Critical + High confidence）；
    /// v0 通道只有 silent / inAppCard，notification 留给 Phase 5c 真机联调。
    public static func interventions(
        brief: Brief,
        planDrifts: [(goalName: String, level: DriftLevel)],
        lifeEvents: [LifeEvent],
        attentionCostThresholdMinor: Int64
    ) -> [Intervention] {
        var queue: [Intervention] = []
        for item in brief.items {
            queue.append(Intervention(
                headline: item.headline, detail: item.detail,
                channel: item.tier == .primary ? .inAppCard : .inAppCard,
                whatYouCanDo: nil
            ))
        }
        for (name, level) in planDrifts {
            switch level {
            case .severe, .constraintBreach:
                queue.append(Intervention(
                    headline: "「\(name)」计划偏离\(level == .constraintBreach ? "严重" : "")",
                    detail: "按当前速度会错过计划节点，建议调整目标或节奏。",
                    channel: level == .constraintBreach ? .inAppCard : .silent,
                    whatYouCanDo: "查看计划 → 调整截止时间或每月储蓄额"
                ))
            case .mild:
                queue.append(Intervention(
                    headline: "「\(name)」轻微落后", detail: "暂不打扰，继续观察。",
                    channel: .silent, whatYouCanDo: nil
                ))
            case .noDrift: break
            }
        }
        for event in lifeEvents where event.kind == .incomeGap {
            queue.append(Intervention(
                headline: event.headline,
                detail: "工资节奏中断会影响现金流预测的可靠性。",
                channel: .inAppCard, whatYouCanDo: "确认是否换发薪日，或手动记一笔收入"
            ))
        }
        // Attention Budget：卡片最多 2 条，其余静默（INV-19）
        var cards = 0
        return queue.map { item in
            if item.channel == .inAppCard {
                cards += 1
                return cards <= 2 ? item : Intervention(headline: item.headline, detail: item.detail, channel: .silent, whatYouCanDo: item.whatYouCanDo)
            }
            return item
        }.sorted { ($0.channel == .inAppCard ? 0 : 1) < ($1.channel == .inAppCard ? 0 : 1) }
    }
}

func fmt(_ v: Int64) -> String {
    let amount = Double(v) / 100
    if amount == amount.rounded() { return String(format: "%.0f", amount) }
    return String(format: "%.2f", amount)
}
