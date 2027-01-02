import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// TDD 加固轮（第 237–262 轮）：对审计 P1 新引擎做边界 / 溢出 / 语义漏洞扫荡。
/// 每一轮先写会红的用例，再修实现；编号与注释里的口径一一对应。
final class EngineHardeningRoundTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12))! }

    // MARK: 多目标规划

    private func goal(_ name: String, target: Int64, months: Int?, saved: Int64 = 0, required: Int64?, id: GoalID = GoalID()) -> GoalProgress {
        let definition = GoalDefinition(
            id: id, name: name, targetMinor: target, currency: cny,
            deadline: months.flatMap { calendar.date(byAdding: .month, value: $0, to: reference) }, createdAt: reference
        )
        return GoalProgress(
            goal: definition, savedMinor: saved, remainingMinor: max(0, target - saved),
            percent: Double(saved) / Double(target) * 100,
            requiredMonthlyMinor: required, projectedNetPaceMonthlyMinor: nil, status: .onTrack
        )
    }

    // 第 237 轮：已完成的目标（remaining == 0）不该再占每月可存预算。
    func testR237CompletedGoalConsumesNoCapacity() {
        let done = goal("已完成", target: 100_000, months: 10, saved: 100_000, required: 50_000)
        let active = goal("进行中", target: 120_000, months: 12, required: 10_000)
        let plan = MultiGoalPlanner.plan(goals: [done, active], monthlyCapacityMinor: 10_000, reference: reference, calendar: calendar)
        XCTAssertEqual(plan.totalRequiredMonthlyMinor, 10_000, "已完成目标不应计入每月需存")
        XCTAssertTrue(plan.feasible, "只需 10,000 ≤ 能存 10,000")
        XCTAssertEqual(plan.allocations.first { $0.name == "已完成" }?.allocatedMonthlyMinor, 0)
        XCTAssertEqual(plan.allocations.first { $0.name == "进行中" }?.allocatedMonthlyMinor, 10_000)
    }

    // 第 238 轮：required 求和不得溢出（Int64.max + 1000 应饱和而不是 trap）。
    func testR238TotalRequiredSaturatesInsteadOfTrapping() {
        let a = goal("天文数字", target: Int64.max, months: 1, required: Int64.max)
        let b = goal("普通", target: 1_000, months: 1, required: 1_000)
        let plan = MultiGoalPlanner.plan(goals: [a, b], monthlyCapacityMinor: 1_000, reference: reference, calendar: calendar)
        XCTAssertEqual(plan.totalRequiredMonthlyMinor, Int64.max, "溢出必须饱和")
        XCTAssertFalse(plan.feasible)
        XCTAssertEqual(plan.shortfallMinor, Int64.max - 1_000)
    }

    // 第 239 轮：截止日已过的目标：拿得到钱也来不及（feasible=false），但仍按缺口分到钱并可算出月数。
    func testR239PastDeadlineGoalIsInfeasible() {
        let late = goal("过期", target: 100_000, months: -1, required: 10_000)
        let plan = MultiGoalPlanner.plan(goals: [late], monthlyCapacityMinor: 10_000, reference: reference, calendar: calendar)
        let alloc = plan.allocations.first!
        XCTAssertEqual(alloc.allocatedMonthlyMinor, 10_000)
        XCTAssertEqual(alloc.projectedCompletionMonths, 10)
        XCTAssertFalse(alloc.feasible, "截止日已过 / 剩余 0 个月 → 来不及")
    }

    // MARK: 风险引擎

    private func liability(minimum: Int64, outstanding: Int64 = 0, limit: Int64? = nil, utilization: Double? = nil, kind: LiabilityKind = .creditCard, currency: CurrencyCode = .cny) -> LiabilitySnapshot {
        LiabilitySnapshot(
            accountID: AccountID(), kind: kind, outstandingMinor: outstanding,
            creditLimitMinor: limit, availableCreditMinor: limit.map { max(0, $0 - outstanding) },
            utilization: utilization, statementPeriod: nil, paymentDueDate: nil,
            minimumPaymentDueMinor: minimum, estimatedMonthlyInterestMinor: 0, estimatedMonthlyFeeMinor: 0,
            currency: currency
        )
    }
    private func income(_ yuan: Int64) -> IncomeModel {
        IncomeModel(medianAmountMinor: yuan * 100, currency: cny, medianIntervalDays: 30, reliability: .salary,
                    occurrences: 6, nextExpectedAt: reference.addingTimeInterval(4 * 86_400),
                    expectedLowMinor: yuan * 100, expectedHighMinor: yuan * 100)
    }

    // 第 240 轮：多笔负债最低还款求和不得溢出（Int64.max + 1 饱和）。
    func testR240DebtMinimumsSumSaturates() {
        let risks = FinancialRiskEngine.assess(
            liquidMinor: 50_000_00, monthlyFixedMinor: 5_000_00, monthlyVariableMinor: 3_000_00,
            incomeModel: income(10_000), liabilities: [liability(minimum: Int64.max), liability(minimum: 1)],
            bufferMinor: nil, base: nil, stress: nil
        )
        let service = risks.first { $0.kind == .debtService }
        XCTAssertEqual(service?.severity, .high)
        XCTAssertEqual(service?.evidenceMinor, Int64.max, "最低还款合计饱和在 Int64.max")
    }

    // 第 241 轮：还款占比阈值——29% 不出声、30% 中、50% 高（边界）。
    func testR241DebtRatioBoundaries() {
        func ratioRisk(_ minimum: Int64) -> FinancialRisk? {
            FinancialRiskEngine.assess(
                liquidMinor: 100_000_00, monthlyFixedMinor: 0, monthlyVariableMinor: 0,
                incomeModel: income(10_000), liabilities: [liability(minimum: minimum, outstanding: minimum, limit: minimum * 10, utilization: 0.1, kind: .consumerLoan)],
                bufferMinor: nil, base: nil, stress: nil
            ).first { $0.kind == .debtService }
        }
        XCTAssertNil(ratioRisk(2_900_00), "29% 不出声")
        XCTAssertEqual(ratioRisk(3_000_00)?.severity, .medium, "30% 中")
        XCTAssertEqual(ratioRisk(5_000_00)?.severity, .high, "50% 高")
    }

    // 第 242 轮：现金跑道边界——6.0 个月不出声、5.9 中、2.0 中、1.9 高。
    func testR242RunwayBoundaries() {
        func runway(_ liquidYuan: Int64) -> FinancialRisk? {
            FinancialRiskEngine.assess(
                liquidMinor: liquidYuan * 100, monthlyFixedMinor: 1_000_00, monthlyVariableMinor: 1_000_00,
                incomeModel: income(10_000), liabilities: [], bufferMinor: nil, base: nil, stress: nil
            ).first { $0.kind == .liquidityRunway }
        }
        // 每月固定+日常 = 2,000 元 → 12,000 元正好 6 个月
        XCTAssertNil(runway(12_000), "刚满 6 个月 → 不出声")
        XCTAssertEqual(runway(11_800)?.severity, .medium, "约 5.9 个月 → 中")
        XCTAssertEqual(runway(4_000)?.severity, .medium, "正好 2 个月仍是中")
        XCTAssertEqual(runway(3_800)?.severity, .high, "1.9 个月 → 高")
    }

    // 第 243 轮：负的月支出输入按 0 处理（没有支出就没有跑道风险，也不出「收入不规律」）。
    func testR243NegativeMonthlyNeedProducesNoRisk() {
        let risks = FinancialRiskEngine.assess(
            liquidMinor: 0, monthlyFixedMinor: -50_000, monthlyVariableMinor: -10_000,
            incomeModel: nil, liabilities: [], bufferMinor: nil, base: nil, stress: nil
        )
        XCTAssertEqual(risks, [])
    }

    // MARK: 预测校准

    private func record(_ p10: Int64, _ p50: Int64, _ p90: Int64, actual: Int64?, day: Int = 1) -> ForecastRecord {
        let made = calendar.date(from: DateComponents(year: 2026, month: 9, day: day, hour: 12))!
        return ForecastRecord(
            id: "r-\\(day)", madeAt: made, horizonDays: 30, currency: "CNY",
            p10Minor: p10, p50Minor: p50, p90Minor: p90, baselineMinor: nil,
            ledgerVersion: 1, inputSnapshot: "s", modelVersion: ForecastEngine.modelVersion,
            actualMinor: actual, evaluatedAt: actual == nil ? nil : made
        )
    }

    // 第 244 轮：calibrate 的区间宽度计算不得溢出（p90=Int64.max, p10=Int64.min）。
    func testR244CalibrateHandlesExtremeIntervalWithoutTrapping() {
        let card = ForecastCalibrator.scorecard(records: [record(8_000, 10_000, 12_000, actual: 10_000)])!
        let out = ForecastCalibrator.calibrate(p10Minor: Int64.min, p50Minor: 0, p90Minor: Int64.max, scorecard: card)
        XCTAssertGreaterThanOrEqual(out.p10Minor, 0, "P10 不能是负数")
        XCTAssertGreaterThanOrEqual(out.p90Minor, out.p10Minor)
    }

    // 第 245 轮：覆盖率正好 0.75（3/4）→ 不再算「区间偏窄」，判 reliable。
    func testR245CoverageBoundary075IsReliable() {
        let records = [
            record(8_000, 10_000, 12_000, actual: 10_000, day: 1),
            record(8_000, 10_000, 12_000, actual: 10_000, day: 2),
            record(8_000, 10_000, 12_000, actual: 10_000, day: 3),
            record(8_000, 10_000, 12_000, actual: 20_000, day: 4),
        ]
        let card = ForecastCalibrator.scorecard(records: records)!
        XCTAssertEqual(card.coveragePercent, 0.75, accuracy: 1e-9)
        XCTAssertEqual(card.reliability, .reliable)
    }

    // 第 246 轮：实际值全是 0 → 偏差不可计算时按 0 呈现、MAPE 为 nil（不产生 NaN）。
    func testR246AllZeroActualsProduceFiniteScorecard() {
        let records = [record(0, 100, 200, actual: 0, day: 1), record(0, 100, 200, actual: 0, day: 2)]
        let card = ForecastCalibrator.scorecard(records: records)!
        XCTAssertEqual(card.biasPercent, 0)
        XCTAssertNil(card.mapePercent, "实际值为 0 时百分比误差没有定义")
        XCTAssertEqual(card.samples, 2)
        XCTAssertFalse(card.biasPercent.isNaN)
    }

    // 第 247 轮：未回填的记录（actualMinor == nil）不计入记分卡样本。
    func testR247UnevaluatedRecordsAreIgnored() {
        let records = [record(8_000, 10_000, 12_000, actual: nil, day: 1), record(8_000, 10_000, 12_000, actual: 11_000, day: 2)]
        let card = ForecastCalibrator.scorecard(records: records)!
        XCTAssertEqual(card.samples, 1)
        XCTAssertEqual(card.reliability, .calibrating)
    }

    // MARK: 事件驱动现金流

    private func event(_ kind: CashflowEvent.Kind, day: Int, minor: Int64) -> CashflowEvent {
        CashflowEvent(date: reference.addingTimeInterval(Double(day) * 86_400), kind: kind, amountMinor: minor, label: "t", source: .user)
    }

    // 第 248 轮：同一天多笔巨额事件求和不得溢出（Int64.max + Int64.max 饱和）。
    func testR248EventAccumulationSaturates() {
        let sim = EventBasedCashflowSimulator.simulate(
            openingCashMinor: 0, events: [event(.income, day: 2, minor: Int64.max), event(.income, day: 2, minor: Int64.max)],
            assumptions: .base, variableDailyMinor: 0, bufferMinor: nil, horizonDays: 5, from: reference, calendar: calendar
        )
        XCTAssertEqual(sim.endBalanceMinor, Int64.max, "溢出饱和，不 trap")
    }

    // 第 249 轮：视界边界——第 0 天的事件不计（起点之前/当天已发生），第 horizon 天计入，horizon+1 不计。
    func testR249HorizonBoundaries() {
        let events = [
            event(.obligation, day: 0, minor: 1_000),
            event(.obligation, day: 1, minor: 200),
            event(.obligation, day: 5, minor: 300),
            event(.obligation, day: 6, minor: 9_999),
        ]
        let sim = EventBasedCashflowSimulator.simulate(
            openingCashMinor: 10_000, events: events, assumptions: .base,
            variableDailyMinor: 0, bufferMinor: nil, horizonDays: 5, from: reference, calendar: calendar
        )
        XCTAssertEqual(sim.endBalanceMinor, 10_000 - 200 - 300, "只计第 1..5 天；第 0 天与第 6 天都不计")
    }

    // 第 250 轮：可变支出缩水超过 100%（-150%）时按 0 计（不能变成负支出/增加余额）。
    func testR250VariableSpendScalingNeverGoesNegative() {
        let sim = EventBasedCashflowSimulator.simulate(
            openingCashMinor: 10_000, events: [], assumptions: CashflowAssumptions(variableSpendDeltaPercent: -150),
            variableDailyMinor: 1_000, bufferMinor: nil, horizonDays: 10, from: reference, calendar: calendar
        )
        XCTAssertEqual(sim.endBalanceMinor, 10_000, "缩水到 0 为止")
    }

    // 第 251 轮：假设的人话解释覆盖各字段；base 的 explanation 是「按现状」。
    func testR251AssumptionExplanations() {
        let planID = RecurringPlanID()
        let a = CashflowAssumptions(
            incomeDelayDays: 7, incomeDeltaPercent: 5, expenseShockMinor: 3_000_00,
            expenseShockOnDay: 12, variableSpendDeltaPercent: -10, skippedPlanIDs: [planID]
        )
        let text = a.explanation
        XCTAssertTrue(text.contains("收入晚 7 天到账"))
        XCTAssertTrue(text.contains("收入多 5%"))
        XCTAssertTrue(text.contains("第 12 天"))
        XCTAssertTrue(text.contains("日常花费少 10%"))
        XCTAssertTrue(text.contains("不算 1 项固定支出"))
        XCTAssertEqual(CashflowAssumptions.base.explanation, "按现状")
        XCTAssertTrue(CashflowAssumptions.base.isBase)
        XCTAssertFalse(CashflowAssumptions.stress(shockMinor: 1).isBase)
    }

    // MARK: 债务优化

    // 第 252 轮：最低还款 + 额外月供求和不得溢出（Int64.max 量级）。
    func testR252DebtMonthlyOutlaySaturates() {
        let outcome = DebtEngine.optimize(
            debts: [DebtEngine.DebtObligation(name: "巨债", balanceMinor: 100_000, annualRatePercent: 12, minimumPaymentMinor: Int64.max)],
            extraMonthlyMinor: Int64.max
        )
        guard case .plans(let plans) = outcome else { return XCTFail("应能给出方案") }
        XCTAssertEqual(plans.baseline.monthsToDebtFree, 1)
        XCTAssertEqual(plans.avalanche.monthsToDebtFree, 1)
    }
}
