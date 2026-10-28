import Foundation
import YuzhangDomain

// ScenarioEngine（What-if，P0 #8 的模拟面）+ PlanningEngine（P0 #9）。
// INV-06：模拟只读，永不写 Ledger；Minimum Cash Path 必算（Sprint 94：中途断裂比终点更重要）。

// MARK: - What-if

public struct ScenarioQuestion: Sendable {
    /// 每月日常支出变化（正=多花，负=省下），minor units。
    public var monthlyExpenseDeltaMinor: Int64
    /// 每月收入变化。
    public var monthlyIncomeDeltaMinor: Int64
    public var horizonDays: Int

    public init(monthlyExpenseDeltaMinor: Int64, monthlyIncomeDeltaMinor: Int64 = 0, horizonDays: Int = 30) {
        self.monthlyExpenseDeltaMinor = monthlyExpenseDeltaMinor
        self.monthlyIncomeDeltaMinor = monthlyIncomeDeltaMinor
        self.horizonDays = horizonDays
    }
}

public struct ScenarioResult: Hashable, Sendable {
    public let baseMinimumCashMinor: Int64
    public let scenarioMinimumCashMinor: Int64
    public let baseEndCashMinor: Int64
    public let scenarioEndCashMinor: Int64
    public let breachDate: Date?            // 击穿缓冲的日期（Minimum Cash Path）
    public let goalCompletionDeltaDays: Int? // 目标完成时间变化
}

public enum ScenarioEngine {
    /// **已验证账本视图**入口（发布路径首选）。
    public static func simulate(
        question: ScenarioQuestion,
        view: VerifiedLedgerView,
        goals: [GoalDefinition],
        bufferMinor: Int64,
        reference: Date,
        currency: CurrencyCode,
        availableCashMinor: Int64? = nil
    ) -> ScenarioResult? {
        simulate(
            question: question, transactions: view.transactions, accounts: view.accounts,
            goals: goals, bufferMinor: bufferMinor, reference: reference,
            currency: currency, availableCashMinor: availableCashMinor
        )
    }

    /// What-if：在当前节奏上叠加假设变化，推演 30 天现金路径与目标完成时间。
    /// 隔离保证：纯函数，输入输出皆是值，不触碰任何存储（INV-06）。
    public static func simulate(
        question: ScenarioQuestion,
        transactions: [Transaction],
        accounts: [Account],
        goals: [GoalDefinition],
        bufferMinor: Int64,
        reference: Date,
        currency: CurrencyCode,
        /// 可用现金（来自账本重放快照）。不传才回落到旧口径（期初 + 本月净流）。
        availableCashMinor: Int64? = nil
    ) -> ScenarioResult? {
        let cashLike = accounts
            .filter {
                ($0.type == .cash || $0.type == .bank || $0.type == .eWallet)
                    && $0.currency == currency && $0.status == .active
            }
            .reduce(Int64(0)) { $0 + $1.initialBalanceMinor }
        let monthStart = monthStart(of: reference)
        let flow = CashflowEngine.cashflow(
            transactions: transactions,
            period: currentMonthToDateInterval(reference: reference, calendar: .current),
            currency: currency
        )
        let available = availableCashMinor ?? (cashLike + flow.netMinor)
        let netDailyBase = netDailyPace(transactions: transactions, reference: reference, currency: currency)

        let horizon = Double(question.horizonDays)
        let deltaDaily = (Double(question.monthlyExpenseDeltaMinor) - Double(question.monthlyIncomeDeltaMinor)) / 30.0

        // `Int64(Double)` 越界会 **trap**（不是抛错）：先用 clamping 兜住（C-23）。
        func toMinor(_ value: Double) -> Int64 {
            guard value.isFinite else { return value.sign == .minus ? Int64.min : Int64.max }
            if value >= Double(Int64.max) { return Int64.max }
            if value <= Double(Int64.min) { return Int64.min }
            return Int64(value.rounded())
        }
        let baseEnd = toMinor(Double(available) + netDailyBase * horizon)
        let scenarioEnd = toMinor(Double(available) + (netDailyBase - deltaDaily) * horizon)

        // **最低点必须逐日推演**（C-10/C-20）：修前直接令 `minimum = end`，
        // 只有"匀速均匀支出"时才成立；一旦有集中付款/预期收入到账，
        // 真实最低点会早于期末出现（甚至期末已恢复而中间击穿过缓冲）。
        // 复用决策引擎的 `cashPath`（同一套逐日逻辑，避免第二份实现）。
        let basePath = DecisionEngine.cashPath(
            starting: available, dailyPace: -netDailyBase, buffer: bufferMinor,
            days: question.horizonDays, reference: reference, calendar: .current
        )
        let scenarioPath = DecisionEngine.cashPath(
            starting: available, dailyPace: -(netDailyBase - deltaDaily), buffer: bufferMinor,
            days: question.horizonDays, reference: reference, calendar: .current
        )
        let baseMin = basePath.minimum
        let scenarioMin = scenarioPath.minimum
        let breach = scenarioPath.breachDate

        var goalDelta: Int?
        if let goal = goals.first, let progressBase = goalCompletionDays(goal: goal, netDaily: netDailyBase) {
            let progressScenario = goalCompletionDays(goal: goal, netDaily: netDailyBase - deltaDaily)
            goalDelta = progressScenario.map { $0 - progressBase }
        }

        return ScenarioResult(
            baseMinimumCashMinor: baseMin, scenarioMinimumCashMinor: scenarioMin,
            baseEndCashMinor: baseEnd, scenarioEndCashMinor: scenarioEnd,
            breachDate: breach, goalCompletionDeltaDays: goalDelta
        )
    }

    static func netDailyPace(transactions: [Transaction], reference: Date, currency: CurrencyCode) -> Double {
        let interval = DateInterval(start: reference.addingTimeInterval(-30 * 86_400), end: reference)
        var income: Double = 0
        var expense: Double = 0
        for t in transactions where t.countsTowardTotals {
            guard t.amount.currency == currency, t.type != .transfer, containsHalfOpen(t.occurredAt, interval) else { continue }
            if t.type == .income { income += Double(t.amount.minorUnits) }
            if t.type == .expense { expense += Double(t.amount.minorUnits) }
            // **退款冲减支出**（C-21）：修前 `.refund` 两个分支都不进，情景推演里
            // 退款对净节奏贡献 0——与现金流口径（`.refund: expense -= …`）不一致。
            if t.type == .refund { expense -= Double(t.amount.minorUnits) }
        }
        return (income - expense) / 30.0
    }

    static func goalCompletionDays(goal: GoalDefinition, netDaily: Double) -> Int? {
        guard netDaily > 0 else { return nil }
        return Int(ceil(Double(goal.targetMinor) / netDaily))
    }

    static func monthStart(of date: Date) -> Date {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone.current
        return c.date(from: c.dateComponents([.year, .month], from: date)) ?? date
    }
}

// MARK: - Planning（目标 → 里程碑 → 偏离检测）

public struct PlanMilestone: Hashable, Sendable {
    public let label: String
    public let dueDate: Date
    public let targetCumulativeMinor: Int64
    public let achieved: Bool
}

public struct FinancialPlan: Hashable, Sendable {
    public let goal: GoalDefinition
    public let milestones: [PlanMilestone]
    /// Plan Drift：按当前速度的目标完成日期 vs 计划截止（nil = 无截止或数据不足）。
    public let projectedCompletion: Date?
    public let driftDays: Int?
    public let driftLevel: DriftLevel
}

public enum DriftLevel: String, Sendable {
    case noDrift, mild, severe, constraintBreach
}

public enum PlanningEngine {
    /// 从目标生成月度里程碑计划，并用实际节奏评估偏离（Plan Drift 分级响应：
    /// mild → 静默观察；severe → 决策面；constraintBreach → 高优风险）。
    public static func plan(
        for goal: GoalDefinition,
        transactions: [Transaction],
        reference: Date,
        timeZone: TimeZone
    ) -> FinancialPlan? {
        let progress = GoalEngine.progress(goal: goal, transactions: transactions, reference: reference)
        guard let deadline = goal.deadline, progress.status != .insufficientData else { return nil }

        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        var milestones: [PlanMilestone] = []
        let months = max(1, Int(ceil(deadline.timeIntervalSince(goal.createdAt) / (30 * 86_400))))
        let pace = Double(progress.savedMinor) / max(1, Double(Int(reference.timeIntervalSince(goal.createdAt) / 86_400)))

        for m in 1...months {
            let due = cal.date(byAdding: .month, value: m, to: goal.createdAt) ?? deadline
            guard due <= deadline else { break }
            let target = min(goal.targetMinor, goal.targetMinor * Int64(m) / Int64(months))
            milestones.append(PlanMilestone(
                label: "第 \(m) 个月",
                dueDate: due,
                targetCumulativeMinor: target,
                achieved: Double(progress.savedMinor) >= Double(target)
            ))
        }

        let projected: Date?
        if progress.projectedNetPaceMonthlyMinor ?? 0 > 0 {
            let daysRemaining = Double(progress.remainingMinor) / (Double(progress.projectedNetPaceMonthlyMinor ?? 0) / 30.0)
            projected = reference.addingTimeInterval(daysRemaining * 86_400)
        } else {
            projected = nil
        }
        var driftDays: Int?
        if let projected {
            driftDays = Int((projected.timeIntervalSince(deadline) / 86_400).rounded())
        }
        let level: DriftLevel
        let deadlinePassed = deadline < reference
        let behind = (milestones.last.map { !$0.achieved } ?? false) || (driftDays ?? 0) > 0 || deadlinePassed
        if deadlinePassed && progress.remainingMinor > 0 { level = .constraintBreach }
        else if (driftDays ?? 0) > 60 { level = .constraintBreach }
        else if behind && (driftDays ?? 30) > 30 { level = .severe }
        else if behind { level = .mild }
        else { level = .noDrift }

        return FinancialPlan(
            goal: goal, milestones: milestones,
            projectedCompletion: projected, driftDays: driftDays, driftLevel: level
        )
    }
}
