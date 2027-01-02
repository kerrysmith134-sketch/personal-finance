import Foundation
import YuzhangDomain
import YuzhangShared

// 审计 P1「Event-based Cashflow Simulation」+「Recurring Commitment Engine」。
//
// 为什么需要：旧的现金流推演（ScenarioEngine / DecisionEngine.cashPath / CashFlowTimelineEngine）
// 把近 30 天净额**平摊到每天**——月底余额可能对，但月中某一天已经击穿：
// 工资 5 号到、房贷 10 号扣、15 号还信用卡，这些**日期**才是流动性风险的真相。
// 而且 CashFlowTimelineEngine 只认"从流水里检测出来的周期"，从不认用户登记的重复计划。
//
// 本文件两件事：
//   1. RecurringCommitmentEngine.upcoming —— 把登记的重复计划 / 检测出的周期变成**日期化事件**；
//   2. EventBasedCashflowSimulator —— 按事件逐日推演，给出 base / stress / upside 三条路径。
// 纯只读推演（INV-06），不改账本；所有数字都是确定性计算，可 Replay。

/// 日期化的现金流事件（推演的原子）。
public struct CashflowEvent: Hashable, Sendable {
    public enum Kind: String, Hashable, Sendable {
        case income
        case obligation          // 固定支出（订阅 / 房租 / 话费）
        case debtPayment         // 贷款月供 / 信用卡最低还款
        case goalContribution    // 目标月存
        case oneOff              // 一次性（用户假设 / 冲击）
        case variableSpend       // 每日可变支出（引擎内部按日展开，不作为输入事件）
    }

    public enum Source: Hashable, Sendable {
        case recurringPlan(RecurringPlanID)
        case detectedSeries(MerchantID)
        case liability(AccountID)
        case incomeModel
        case goal(GoalID)
        case user
    }

    public let date: Date
    public let kind: Kind
    /// 正数；方向由 kind 决定（income 为流入，其余为流出）。
    public let amountMinor: Int64
    public let label: String
    public let source: Source

    public init(date: Date, kind: Kind, amountMinor: Int64, label: String, source: Source) {
        self.date = date
        self.kind = kind
        self.amountMinor = max(0, amountMinor)
        self.label = label
        self.source = source
    }

    /// 对现金余额的影响（带符号）。
    public var signedMinor: Int64 {
        kind == .income ? amountMinor : -amountMinor
    }
}

// MARK: - 1. 固定承诺的前向发生器

public enum RecurringCommitmentEngine {
    /// 登记的重复计划 → `[from, from + days]` 内的日期化事件。
    ///
    /// · 暂停的计划不出事件；
    /// · `nextDueAt` 已经过期（上期没记）→ 从"现在"起推下一期（过期账归 materialize 补记，不混进未来）；
    /// · 月末夹取由 `RecurringPlanEngine.nextDue` 统一负责（每期从原始 day 重夹，不会停在 28/30）。
    public static func upcoming(
        plans: [RecurringPlan], from reference: Date, days: Int, calendar: Calendar
    ) -> [CashflowEvent] {
        let horizon = calendar.date(byAdding: .day, value: max(0, days), to: reference) ?? reference
        var events: [CashflowEvent] = []
        for plan in plans where plan.isActive && plan.amountMinor > 0 {
            var due = plan.nextDueAt
            if due <= reference { due = RecurringPlanEngine.nextDue(after: reference, cadence: plan.cadence, calendar: calendar) }
            var guard_ = 0
            while due <= horizon && guard_ < 400 {
                events.append(CashflowEvent(
                    date: due, kind: .obligation, amountMinor: plan.amountMinor,
                    label: plan.name, source: .recurringPlan(plan.id)
                ))
                due = RecurringPlanEngine.nextDue(after: due, cadence: plan.cadence, calendar: calendar)
                guard_ += 1
            }
        }
        return events.sorted { $0.date < $1.date }
    }

    /// 从流水里检测出的周期序列 → 同样日期化（与登记计划共用一套推演口径）。
    public static func upcoming(
        series: [RecurringSeries], from reference: Date, days: Int
    ) -> [CashflowEvent] {
        let horizon = reference.addingTimeInterval(Double(max(0, days)) * 86_400)
        var events: [CashflowEvent] = []
        for s in series where s.medianAmountMinor > 0 {
            var due = s.nextExpectedAt
            if due <= reference { due = reference.addingTimeInterval(Double(max(1, s.intervalDays)) * 86_400) }
            var guard_ = 0
            while due <= horizon && guard_ < 400 {
                events.append(CashflowEvent(
                    date: due, kind: s.kind == .subscription ? .obligation : .debtPayment,
                    amountMinor: s.medianAmountMinor, label: "周期支出", source: .detectedSeries(s.merchantID)
                ))
                due = due.addingTimeInterval(Double(max(1, s.intervalDays)) * 86_400)
                guard_ += 1
            }
        }
        return events.sorted { $0.date < $1.date }
    }
}

// MARK: - 2. 事件驱动现金流模拟

/// 推演假设。**每条假设都要能用人话解释**（`explanation`），否则用户看到的只是一个"最低 ¥X"。
public struct CashflowAssumptions: Hashable, Sendable {
    /// 收入到账延迟（天）——stress 的核心：发薪晚了，但账单不会晚。
    public var incomeDelayDays: Int = 0
    /// 收入变化（%）：+5 表示多 5%。
    public var incomeDeltaPercent: Double = 0
    /// 一次性支出冲击（分）。
    public var expenseShockMinor: Int64 = 0
    /// 冲击落在第几天（从起点起算）；nil = 第 15 天（月中，最不巧的时点之一）。
    public var expenseShockOnDay: Int?
    /// 每日可变支出变化（%）：-10 表示少花 10%。
    public var variableSpendDeltaPercent: Double = 0
    /// 这次推演里不算哪些计划（用户问"把 Netflix 取了会怎样"）。
    public var skippedPlanIDs: Set<RecurringPlanID> = []

    public init(
        incomeDelayDays: Int = 0, incomeDeltaPercent: Double = 0, expenseShockMinor: Int64 = 0,
        expenseShockOnDay: Int? = nil, variableSpendDeltaPercent: Double = 0, skippedPlanIDs: Set<RecurringPlanID> = []
    ) {
        self.incomeDelayDays = max(0, incomeDelayDays)
        self.incomeDeltaPercent = incomeDeltaPercent
        self.expenseShockMinor = max(0, expenseShockMinor)
        self.expenseShockOnDay = expenseShockOnDay
        self.variableSpendDeltaPercent = variableSpendDeltaPercent
        self.skippedPlanIDs = skippedPlanIDs
    }

    public static let base = CashflowAssumptions()

    /// 压力情景：收入晚 7 天到账 + 月中一次性支出（金额由调用方按用户自己的数据定）。
    public static func stress(shockMinor: Int64) -> CashflowAssumptions {
        CashflowAssumptions(incomeDelayDays: 7, expenseShockMinor: shockMinor, expenseShockOnDay: 15)
    }

    /// 上行情景：收入多 5%、可变支出少 10%。
    public static func upside() -> CashflowAssumptions {
        CashflowAssumptions(incomeDeltaPercent: 5, variableSpendDeltaPercent: -10)
    }

    public var isBase: Bool { self == .base }

    /// 人话版假设（空 = 按现状）。
    public var explanation: String {
        var parts: [String] = []
        if incomeDelayDays > 0 { parts.append("收入晚 \(incomeDelayDays) 天到账") }
        if incomeDeltaPercent != 0 { parts.append("收入\(incomeDeltaPercent > 0 ? "多" : "少") \(abs(Int(incomeDeltaPercent)))%") }
        if expenseShockMinor > 0 {
            parts.append("第 \(expenseShockOnDay ?? 15) 天多一笔 \(MoneyText.format(minor: expenseShockMinor))")
        }
        if variableSpendDeltaPercent != 0 {
            parts.append("日常花费\(variableSpendDeltaPercent > 0 ? "多" : "少") \(abs(Int(variableSpendDeltaPercent)))%")
        }
        if !skippedPlanIDs.isEmpty { parts.append("不算 \(skippedPlanIDs.count) 项固定支出") }
        return parts.isEmpty ? "按现状" : parts.joined(separator: "；")
    }
}

public enum CashflowScenarioKind: String, CaseIterable, Hashable, Sendable {
    case base, stress, upside, custom

    public var displayName: String {
        switch self {
        case .base: return "基准"
        case .stress: return "压力"
        case .upside: return "上行"
        case .custom: return "假设"
        }
    }
}

public struct CashflowSimulation: Hashable, Sendable {
    public let kind: CashflowScenarioKind
    public let assumptions: CashflowAssumptions
    /// 含起点（第 0 天）共 horizonDays + 1 个点。
    public let points: [CashFlowPoint]
    public let minimum: CashFlowPoint
    public let endBalanceMinor: Int64
    /// 余额首次低于 0 的日期。
    public let firstBreachDate: Date?
    /// 余额低于缓冲线的所有日子（含击穿日）。
    public let riskDates: [Date]
    /// 人话证据：每个日期化事件一行 + 假设一行（用户能看到"这笔钱哪天走"）。
    public let evidence: [String]

    /// 起点现金。
    public var openingMinor: Int64 { points.first?.balanceMinor ?? 0 }
}

public struct CashflowScenario: Hashable, Sendable {
    public let kind: CashflowScenarioKind
    public let assumptions: CashflowAssumptions
    public let simulation: CashflowSimulation
}

public enum EventBasedCashflowSimulator {
    /// 按日期化事件逐日推演。
    ///
    /// - `variableDailyMinor`：每日可变支出（不含事件里的固定项）；
    /// - `bufferMinor`：安全底线（nil = 不设）；余额低于它记为风险日，低于 0 记为击穿。
    public static func simulate(
        openingCashMinor: Int64,
        events: [CashflowEvent],
        assumptions: CashflowAssumptions,
        variableDailyMinor: Int64,
        bufferMinor: Int64?,
        horizonDays: Int,
        from reference: Date,
        calendar: Calendar
    ) -> CashflowSimulation {
        let days = max(0, horizonDays)
        var scaledVariable = Double(max(0, variableDailyMinor)) * (1 + assumptions.variableSpendDeltaPercent / 100)
        scaledVariable = max(0, scaledVariable)

        // 事件按日分桶（应用假设：收入延迟 / 收入比例；跳过的计划不算；一次性冲击）。
        var byDay: [Int: Int64] = [:]
        var evidence: [String] = []
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "MM-dd"
        func offset(of date: Date) -> Int? {
            let o = calendar.dateComponents([.day], from: calendar.startOfDay(for: reference), to: calendar.startOfDay(for: date)).day
            guard let o, o >= 1, o <= days else { return nil }
            return o
        }
        for event in events.sorted(by: { $0.date < $1.date }) {
            if case .recurringPlan(let id) = event.source, assumptions.skippedPlanIDs.contains(id) { continue }
            var date = event.date
            var amount = event.amountMinor
            if event.kind == .income {
                if assumptions.incomeDelayDays > 0 {
                    date = calendar.date(byAdding: .day, value: assumptions.incomeDelayDays, to: date) ?? date
                }
                amount = SafeInt64.convertingSaturating(Double(amount) * (1 + assumptions.incomeDeltaPercent / 100))
            }
            guard let o = offset(of: date) else { continue }   // 起点之前 / 视界之后的不计
            let signed: Int64 = event.kind == .income ? amount : -amount
            byDay[o] = SafeInt64.adding(byDay[o] ?? 0, signed)
            evidence.append("\(formatter.string(from: date)) \(event.label) \(event.kind == .income ? "+" : "−")\(MoneyText.format(minor: amount))")
        }
        if assumptions.expenseShockMinor > 0 {
            let o = min(days, max(1, assumptions.expenseShockOnDay ?? 15))
            if days >= 1 {
                byDay[o] = SafeInt64.subtracting(byDay[o] ?? 0, assumptions.expenseShockMinor)
                evidence.append("\(formatter.string(from: calendar.date(byAdding: .day, value: o, to: reference) ?? reference)) 一次性支出 −\(MoneyText.format(minor: assumptions.expenseShockMinor))")
            }
        }
        if scaledVariable > 0 {
            evidence.append("每天日常花费 −\(MoneyText.format(minor: Int64(scaledVariable.rounded())))\(assumptions.variableSpendDeltaPercent != 0 ? "（已按假设调整）" : "")")
        }
        if !assumptions.isBase { evidence.append("假设：\(assumptions.explanation)") }

        var balance = openingCashMinor
        var points: [CashFlowPoint] = [CashFlowPoint(date: reference, balanceMinor: balance)]
        var minimum = points[0]
        var breach: Date?
        var riskDates: [Date] = []
        for o in 1...days {
            let day = calendar.date(byAdding: .day, value: o, to: reference) ?? reference
            let variable = SafeInt64.convertingSaturating(scaledVariable.rounded())
            balance = SafeInt64.adding(balance, -variable)
            if let net = byDay[o] { balance = SafeInt64.adding(balance, net) }
            let point = CashFlowPoint(date: day, balanceMinor: balance)
            points.append(point)
            if point.balanceMinor < minimum.balanceMinor { minimum = point }
            if balance < 0, breach == nil { breach = day }
            if let bufferMinor, balance < bufferMinor { riskDates.append(day) }
        }
        let kind: CashflowScenarioKind = assumptions.isBase ? .base : .custom
        return CashflowSimulation(
            kind: kind, assumptions: assumptions, points: points, minimum: minimum,
            endBalanceMinor: balance, firstBreachDate: breach, riskDates: riskDates, evidence: evidence
        )
    }

    /// 三条路径一起算（基准 / 压力 / 上行），方便并排比较"最低点"与"风险日"。
    public static func scenarios(
        openingCashMinor: Int64,
        events: [CashflowEvent],
        variableDailyMinor: Int64,
        bufferMinor: Int64?,
        horizonDays: Int,
        from reference: Date,
        calendar: Calendar,
        stress: CashflowAssumptions,
        upside: CashflowAssumptions = .upside()
    ) -> [CashflowScenario] {
        func run(_ kind: CashflowScenarioKind, _ a: CashflowAssumptions) -> CashflowScenario {
            var sim = simulate(
                openingCashMinor: openingCashMinor, events: events, assumptions: a,
                variableDailyMinor: variableDailyMinor, bufferMinor: bufferMinor,
                horizonDays: horizonDays, from: reference, calendar: calendar
            )
            if sim.kind != kind { sim = CashflowSimulation(kind: kind, assumptions: sim.assumptions, points: sim.points, minimum: sim.minimum, endBalanceMinor: sim.endBalanceMinor, firstBreachDate: sim.firstBreachDate, riskDates: sim.riskDates, evidence: sim.evidence) }
            return CashflowScenario(kind: kind, assumptions: a, simulation: sim)
        }
        return [
            run(.base, .base),
            run(.stress, stress),
            run(.upside, upside),
        ]
    }
}
