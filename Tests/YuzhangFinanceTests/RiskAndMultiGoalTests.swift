import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 审计 P1「Financial Risk Engine」与「Multi-goal Planning Engine」——两者此前都不存在。
///
/// 风险引擎的纪律：**每条风险都有数字证据，没事就不出声**（不为了"显得智能"凑条目）；
/// 收入不规律时**不编收入**，而是明说"按 X 个月固定支出估算"。
/// 多目标规划的纪律：目标之间会抢同一笔可存金额——Σ"每月需存"超过能存的，必须有结论
/// （哪个来不及、差多少），而不是各算各的、各自都说"进度正常"。
final class RiskAndMultiGoalTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private let cny = CurrencyCode.cny
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))! }

    private func income(_ yuan: Int64, interval: Int = 30, reliability: IncomeModel.Reliability = .salary) -> IncomeModel {
        IncomeModel(medianAmountMinor: yuan * 100, currency: cny, medianIntervalDays: interval, reliability: reliability,
                    occurrences: 6, nextExpectedAt: reference.addingTimeInterval(4 * 86_400),
                    expectedLowMinor: yuan * 100, expectedHighMinor: yuan * 100)
    }
    private func income(_ monthlyYuan: Int64) -> IncomeModel {
        self.income(monthlyYuan, interval: 30, reliability: .salary)
    }

    private func simulation(minimumMinor: Int64, breach: Bool, riskDays: Int) -> CashflowSimulation {
        var points: [CashFlowPoint] = []
        for d in 0...30 { points.append(CashFlowPoint(date: reference.addingTimeInterval(Double(d) * 86_400), balanceMinor: minimumMinor)) }
        return CashflowSimulation(
            kind: .base, assumptions: .base, points: points,
            minimum: points[10], endBalanceMinor: minimumMinor,
            firstBreachDate: breach ? reference.addingTimeInterval(10 * 86_400) : nil,
            riskDates: (0..<riskDays).map { reference.addingTimeInterval(Double($0) * 86_400) }, evidence: []
        )
    }

    // MARK: 风险引擎

    // 第 154 轮：现金只够 1 个月固定+日常 → 高风险，带月数（< 2 个月都算风险）。
    func testShortRunwayIsHighRisk() {
        let risks = FinancialRiskEngine.assess(
            liquidMinor: 3_000_00, monthlyFixedMinor: 2_000_00, monthlyVariableMinor: 1_000_00,
            incomeModel: income(10_000), liabilities: [], bufferMinor: 5_000_00,
            base: simulation(minimumMinor: 3_000_00, breach: false, riskDays: 0),
            stress: simulation(minimumMinor: 3_000_00, breach: false, riskDays: 0)
        )
        let runway = risks.first { $0.kind == .liquidityRunway }
        XCTAssertEqual(runway?.severity, .high)
        XCTAssertEqual(runway?.evidenceMinor, 3_000_00)
        XCTAssertTrue(runway?.detail.contains("1 个月") == true, runway?.detail ?? "")
    }

    // 第 154 轮续：2–6 个月是中风险，≥6 个月不出声。
    func testRunwayThresholds() {
        func runway(_ liquid: Int64) -> FinancialRisk? {
            FinancialRiskEngine.assess(
                liquidMinor: liquid, monthlyFixedMinor: 1_000_00, monthlyVariableMinor: 1_000_00,
                incomeModel: income(10_000), liabilities: [], bufferMinor: 1_000_00,
                base: simulation(minimumMinor: liquid, breach: false, riskDays: 0),
                stress: simulation(minimumMinor: liquid, breach: false, riskDays: 0)
            ).first { $0.kind == .liquidityRunway }
        }
        XCTAssertEqual(runway(8_000_00)?.severity, .medium, "4 个月 → 中")
        XCTAssertNil(runway(20_000_00), "10 个月 → 不出声")
    }

    // 第 155 轮：压力情景下透支 → 高风险并点名日期；只击穿缓冲线 → 中风险。
    func testBreachAndBufferRisks() {
        let risks = FinancialRiskEngine.assess(
            liquidMinor: 50_000_00, monthlyFixedMinor: 5_000_00, monthlyVariableMinor: 3_000_00,
            incomeModel: income(20_000), liabilities: [], bufferMinor: 10_000_00,
            base: simulation(minimumMinor: 40_000_00, breach: false, riskDays: 0),
            stress: simulation(minimumMinor: -2_000_00, breach: true, riskDays: 5)
        )
        let breach = risks.first { $0.kind == .stressBreach }
        XCTAssertEqual(breach?.severity, .high)
        XCTAssertEqual(breach?.date, reference.addingTimeInterval(10 * 86_400))
        XCTAssertTrue(breach?.detail.contains("压力") == true, breach?.detail ?? "")

        let bufferOnly = FinancialRiskEngine.assess(
            liquidMinor: 50_000_00, monthlyFixedMinor: 5_000_00, monthlyVariableMinor: 3_000_00,
            incomeModel: income(20_000), liabilities: [], bufferMinor: 10_000_00,
            base: simulation(minimumMinor: 8_000_00, breach: false, riskDays: 12),
            stress: simulation(minimumMinor: 8_000_00, breach: false, riskDays: 12)
        ).first { $0.kind == .bufferBreach }
        XCTAssertEqual(bufferOnly?.severity, .medium)
        XCTAssertTrue(bufferOnly?.detail.contains("12") == true, bufferOnly?.detail ?? "")
    }

    // 第 156 轮：还款占收入 60% → 高；信用卡额度用满 90% → 中。
    func testDebtServiceAndUtilization() {
        let card = AccountID()
        let liability = LiabilitySnapshot(
            accountID: card, kind: .creditCard, outstandingMinor: 9_000_00,
            creditLimitMinor: 10_000_00, availableCreditMinor: 1_000_00, utilization: 0.9,
            statementPeriod: nil, paymentDueDate: reference.addingTimeInterval(14 * 86_400),
            minimumPaymentDueMinor: 6_000_00, estimatedMonthlyInterestMinor: 0, estimatedMonthlyFeeMinor: 0,
            currency: cny
        )
        let risks = FinancialRiskEngine.assess(
            liquidMinor: 50_000_00, monthlyFixedMinor: 5_000_00, monthlyVariableMinor: 3_000_00,
            incomeModel: income(10_000), liabilities: [liability], bufferMinor: 10_000_00,
            base: simulation(minimumMinor: 40_000_00, breach: false, riskDays: 0),
            stress: simulation(minimumMinor: 40_000_00, breach: false, riskDays: 0)
        )
        let service = risks.first { $0.kind == .debtService }
        XCTAssertEqual(service?.severity, .high, "6000/10000 = 60%")
        XCTAssertTrue(service?.detail.contains("60") == true, service?.detail ?? "")
        XCTAssertEqual(risks.first { $0.kind == .cardUtilization }?.severity, .high, "90% 已用 = 高")
        let mild = LiabilitySnapshot(
            accountID: card, kind: .creditCard, outstandingMinor: 8_500_00,
            creditLimitMinor: 10_000_00, availableCreditMinor: 1_500_00, utilization: 0.85,
            statementPeriod: nil, paymentDueDate: nil, minimumPaymentDueMinor: 0, estimatedMonthlyInterestMinor: 0
        )
        XCTAssertEqual(FinancialRiskEngine.assess(
            liquidMinor: 50_000_00, monthlyFixedMinor: 5_000_00, monthlyVariableMinor: 3_000_00,
            incomeModel: income(20_000), liabilities: [mild], bufferMinor: 10_000_00,
            base: nil, stress: nil
        ).first { $0.kind == .cardUtilization }?.severity, .medium, "85% = 中")
    }

    // 第 157 轮：收入不规律 → 不编收入；给一条信息级提示（按固定支出估能撑多久），不算风险等级。
    func testIrregularIncomeIsStatedNotInvented() {
        let risks = FinancialRiskEngine.assess(
            liquidMinor: 12_000_00, monthlyFixedMinor: 4_000_00, monthlyVariableMinor: 2_000_00,
            incomeModel: nil, liabilities: [], bufferMinor: 3_000_00,
            base: simulation(minimumMinor: 12_000_00, breach: false, riskDays: 0),
            stress: simulation(minimumMinor: 12_000_00, breach: false, riskDays: 0)
        )
        let note = risks.first { $0.kind == .incomeIrregular }
        XCTAssertEqual(note?.severity, .info)
        XCTAssertTrue(note?.detail.contains("2 个月") == true, note?.detail ?? "")
        XCTAssertNil(risks.first { $0.kind == .debtService }, "没有收入模型就不该算还款占比")
    }

    // 第 158 轮：没事就不出声——健康账本返回空；有风险时按严重度排序。
    func testHealthyLedgerIsSilentAndRisksAreSorted() {
        let healthy = FinancialRiskEngine.assess(
            liquidMinor: 100_000_00, monthlyFixedMinor: 5_000_00, monthlyVariableMinor: 3_000_00,
            incomeModel: income(20_000), liabilities: [], bufferMinor: 10_000_00,
            base: simulation(minimumMinor: 60_000_00, breach: false, riskDays: 0),
            stress: simulation(minimumMinor: 50_000_00, breach: false, riskDays: 0)
        )
        XCTAssertEqual(healthy, [])
        let trouble = FinancialRiskEngine.assess(
            liquidMinor: 1_000_00, monthlyFixedMinor: 5_000_00, monthlyVariableMinor: 3_000_00,
            incomeModel: income(20_000), liabilities: [], bufferMinor: 10_000_00,
            base: simulation(minimumMinor: 500_00, breach: false, riskDays: 20),
            stress: simulation(minimumMinor: -100_00, breach: true, riskDays: 25)
        )
        XCTAssertEqual(trouble.map(\.severity), [.high, .high, .medium], "\(trouble.map(\.kind))")
    }

    // MARK: 多目标规划

    private func goal(_ name: String, target yuan: Int64, monthsToDeadline: Int?, id: GoalID = GoalID()) -> GoalDefinition {
        GoalDefinition(id: id, name: name, targetMinor: yuan * 100, currency: cny,
                       deadline: monthsToDeadline.flatMap { calendar.date(byAdding: .month, value: $0, to: reference) },
                       createdAt: reference)
    }
    private func progress(_ goal: GoalDefinition, savedYuan: Int64, requiredMonthlyYuan: Int64?) -> GoalProgress {
        let saved = savedYuan * 100
        let remaining = max(0, goal.targetMinor - saved)
        return GoalProgress(
            goal: goal, savedMinor: saved, remainingMinor: remaining,
            percent: goal.targetMinor == 0 ? 0 : Double(saved) / Double(goal.targetMinor) * 100,
            requiredMonthlyMinor: requiredMonthlyYuan.map { $0 * 100 }, projectedNetPaceMonthlyMinor: nil,
            status: .onTrack
        )
    }

    // 第 159 轮：都来得及 → 每个按自己的节奏存。
    func testFeasibleGoalsGetTheirOwnPace() {
        let a = goal("旅行", target: 12_000, monthsToDeadline: 12), b = goal("电脑", target: 6_000, monthsToDeadline: 6)
        let plan = MultiGoalPlanner.plan(
            goals: [progress(a, savedYuan: 0, requiredMonthlyYuan: 1_000), progress(b, savedYuan: 0, requiredMonthlyYuan: 1_000)],
            monthlyCapacityMinor: 3_000_00, reference: reference, calendar: calendar
        )
        XCTAssertTrue(plan.feasible)
        XCTAssertEqual(plan.totalRequiredMonthlyMinor, 2_000_00)
        XCTAssertEqual(plan.allocations.map(\.allocatedMonthlyMinor), [1_000_00, 1_000_00])
        XCTAssertEqual(plan.allocations.first { $0.name == "旅行" }?.projectedCompletionMonths, 12)
    }

    // 第 160 轮：Σ需存 > 能存 → 不可行；截止日近的先保，远的只分到剩余；结论说清差多少。
    func testOvercommittedGoalsPrioritizeNearerDeadline() {
        let near = goal("近的", target: 18_000, monthsToDeadline: 12), far = goal("远的", target: 36_000, monthsToDeadline: 24)
        let plan = MultiGoalPlanner.plan(
            goals: [progress(far, savedYuan: 0, requiredMonthlyYuan: 1_500), progress(near, savedYuan: 0, requiredMonthlyYuan: 1_500)],
            monthlyCapacityMinor: 2_000_00, reference: reference, calendar: calendar
        )
        XCTAssertFalse(plan.feasible)
        XCTAssertEqual(plan.totalRequiredMonthlyMinor, 3_000_00)
        XCTAssertEqual(plan.shortfallMinor, 1_000_00)
        let nearAlloc = plan.allocations.first { $0.name == "近的" }!
        let farAlloc = plan.allocations.first { $0.name == "远的" }!
        XCTAssertEqual(nearAlloc.allocatedMonthlyMinor, 1_500_00, "截止日近的先按需存")
        XCTAssertEqual(farAlloc.allocatedMonthlyMinor, 500_00, "远的只分到剩余")
        XCTAssertTrue(nearAlloc.feasible); XCTAssertFalse(farAlloc.feasible)
        XCTAssertEqual(farAlloc.projectedCompletionMonths, 72, "36,000 / 500 = 72 个月")
        XCTAssertTrue(plan.conclusion.contains("远的") && plan.conclusion.contains("1,000"), plan.conclusion)
    }

    // 第 161 轮：没截止日的目标排在有截止日的之后；没钱剩就分 0，并明说"按现在存不下来"。
    func testOpenEndedGoalsGetLeftover() {
        let dated = goal("有期", target: 6_000, monthsToDeadline: 6), open = goal("无期", target: 10_000, monthsToDeadline: nil)
        let plan = MultiGoalPlanner.plan(
            goals: [progress(open, savedYuan: 0, requiredMonthlyYuan: 800), progress(dated, savedYuan: 0, requiredMonthlyYuan: 1_000)],
            monthlyCapacityMinor: 1_200_00, reference: reference, calendar: calendar
        )
        XCTAssertFalse(plan.feasible, "总需 1800 > 1200")
        XCTAssertEqual(plan.allocations.first { $0.name == "有期" }?.allocatedMonthlyMinor, 1_000_00)
        XCTAssertEqual(plan.allocations.first { $0.name == "无期" }?.allocatedMonthlyMinor, 200_00)
        XCTAssertEqual(plan.allocations.first { $0.name == "无期" }?.projectedCompletionMonths, 50, "10,000 / 200 = 50 个月")
    }

    // 第 162 轮：能存的为 0 / 负数 → 全部不可行、不崩。
    func testZeroCapacityIsAllInfeasible() {
        let g = goal("目标", target: 5_000, monthsToDeadline: 10)
        let plan = MultiGoalPlanner.plan(
            goals: [progress(g, savedYuan: 0, requiredMonthlyYuan: 500)], monthlyCapacityMinor: 0,
            reference: reference, calendar: calendar
        )
        XCTAssertFalse(plan.feasible)
        XCTAssertEqual(plan.allocations.first?.allocatedMonthlyMinor, 0)
        XCTAssertNil(plan.allocations.first?.projectedCompletionMonths, "每月 0 → 永远存不到，不能给个日期")
    }
}
