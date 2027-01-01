import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 审计 P1「Event-based Cashflow Simulation」。
///
/// 旧路径（ScenarioEngine / DecisionEngine.cashPath）把近 30 天净额**平摊到每天**：
/// 月底余额可能对，但月中某一天已经击穿——工资 5 号到、房贷 10 号扣、15 号还信用卡，
/// 这些日期才是流动性风险的真相。本引擎按**日期化事件**逐日推演，并给出 base / stress / upside。
final class EventBasedCashflowTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    /// 2026-11-01 00:00（周日）。
    private var start: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 1))! }
    private func date(_ d: Int) -> Date { calendar.date(byAdding: .day, value: d, to: start)! }
    private let cny = CurrencyCode.cny

    private func event(_ kind: CashflowEvent.Kind, day: Int, yuan: Int64, label: String,
                       source: CashflowEvent.Source = .user) -> CashflowEvent {
        CashflowEvent(date: date(day), kind: kind, amountMinor: yuan * 100, label: label, source: source)
    }

    // MARK: 前向发生器

    // 第 146 轮：登记的重复计划 → 未来 90 天的日期化事件（月末夹取、每期一条、不回头）。
    func testUpcomingOccurrencesFromPlans() {
        let plan = RecurringPlan(
            name: "房贷", amountMinor: 4_823_00, currency: cny, categoryID: nil, accountID: nil,
            cadence: .monthly(day: 10), nextDueAt: date(9), isPaused: false, note: nil, createdAt: start
        )
        let events = RecurringCommitmentEngine.upcoming(plans: [plan], from: start, days: 90, calendar: calendar)
        XCTAssertEqual(events.count, 3, "11-10、12-10、01-10")
        XCTAssertEqual(events.map(\.amountMinor), [4_823_00, 4_823_00, 4_823_00])
        XCTAssertEqual(calendar.component(.day, from: events[0].date), 10)
        XCTAssertEqual(calendar.component(.month, from: events[2].date), 1, "跨年也要对")
        XCTAssertEqual(events[0].source, .recurringPlan(plan.id))
    }

    // 第 147 轮：月末计划（31 号）在 11 月 → 12 月应落 12-31，再下月 01-31（不停在 28/30）。
    func testUpcomingOccurrencesClampMonthEnd() {
        let plan = RecurringPlan(
            name: "房租", amountMinor: 3_000_00, currency: cny, categoryID: nil, accountID: nil,
            cadence: .monthly(day: 31), nextDueAt: date(29), isPaused: false, note: nil, createdAt: start
        )
        // nextDueAt = 11-30（已是夹取后的日期）；之后每期从原始 day=31 重夹：12-31、01-31
        let events = RecurringCommitmentEngine.upcoming(plans: [plan], from: start, days: 95, calendar: calendar)
        XCTAssertEqual(events.map { calendar.dateComponents([.month, .day], from: $0.date) },
                       [DateComponents(month: 11, day: 30), DateComponents(month: 12, day: 31), DateComponents(month: 1, day: 31)])
    }

    // 第 148 轮：暂停的计划不出事件；已过期的下次日期从"现在"往后推，不把过期账算进未来。
    func testUpcomingSkipsPausedAndOverdue() {
        let paused = RecurringPlan(
            name: "停掉的订阅", amountMinor: 1_500, currency: cny, categoryID: nil, accountID: nil,
            cadence: .monthly(day: 5), nextDueAt: date(4), isPaused: true, note: nil, createdAt: start
        )
        let overdue = RecurringPlan(
            name: "过期未记", amountMinor: 2_000, currency: cny, categoryID: nil, accountID: nil,
            cadence: .monthly(day: 5), nextDueAt: date(-20), isPaused: false, note: nil, createdAt: start
        )
        let events = RecurringCommitmentEngine.upcoming(plans: [paused, overdue], from: start, days: 70, calendar: calendar)
        XCTAssertEqual(events.count, 2, "只有过期计划出事件：12-05、01-05（70 天视界到 01-10）")
        XCTAssertEqual(events.map { calendar.dateComponents([.month, .day], from: $0.date) },
                       [DateComponents(month: 12, day: 5), DateComponents(month: 1, day: 5)])
        XCTAssertTrue(events.allSatisfy { $0.date > start })
    }

    // MARK: 模拟器

    // 第 149 轮（核心）：月薪 20,000 到账日 5 号，房贷 10 号、信用卡 15 号、每天可变 300。
    // 平摊口径（净额/天）永远为正、永远不击穿；按日期推演，月初发薪前的几天最低。
    func testDatedEventsRevealMidMonthDip() {
        let events = [
            event(.income, day: 5, yuan: 20_000, label: "工资", source: .incomeModel),
            event(.debtPayment, day: 10, yuan: 4_823, label: "房贷"),
            event(.obligation, day: 15, yuan: 6_000, label: "信用卡"),
        ]
        let sim = EventBasedCashflowSimulator.simulate(
            openingCashMinor: 8_000_00, events: events, assumptions: .base,
            variableDailyMinor: 300_00, bufferMinor: 5_000_00, horizonDays: 30, from: start, calendar: calendar
        )
        XCTAssertEqual(sim.points.count, 31, "含起点共 31 个点")
        // 第 4 天（发薪前）：8000 − 4×300 = 6800；第 5 天发薪后 26000
        XCTAssertEqual(sim.points[4].balanceMinor, 6_800_00)
        XCTAssertEqual(sim.points[5].balanceMinor, 26_500_00, "发薪当天：6800 − 300 + 20000")
        XCTAssertEqual(sim.minimum.balanceMinor, 6_800_00, "最低点在发薪前——平摊口径看不到它")
        XCTAssertEqual(sim.minimum.date, date(4))
        XCTAssertEqual(sim.firstBreachDate, nil)
        XCTAssertEqual(sim.riskDates, [], "全程在缓冲线之上")
        let opening: Int64 = 8_000_00
        let oneMonthIncome: Int64 = 20_000_00
        let fixedOut: Int64 = 4_823_00 + 6_000_00
        let variableOut: Int64 = 30 * 300_00
        let expectedEnd: Int64 = opening + oneMonthIncome - fixedOut - variableOut
        XCTAssertEqual(sim.endBalanceMinor, expectedEnd)
    }

    // 第 150 轮：缓冲击穿与透支是两件事——先击穿缓冲线（风险日），再透支（breach）。
    func testRiskDatesPrecedeBreach() {
        let events = [event(.obligation, day: 3, yuan: 5_000, label: "一笔大额")]
        let sim = EventBasedCashflowSimulator.simulate(
            openingCashMinor: 4_000_00, events: events, assumptions: .base,
            variableDailyMinor: 200_00, bufferMinor: 3_000_00, horizonDays: 10, from: start, calendar: calendar
        )
        // 第 3 天末：4000 − 3×200 − 5000 = −1600 → 当天透支；第 1 天末 3800（< 3000? 否），第 2 天 3600（否）
        // 风险日：余额低于缓冲线的日子。第 3 天起每天都低于。
        XCTAssertEqual(sim.firstBreachDate, date(3))
        XCTAssertEqual(sim.riskDates.first, date(3))
        XCTAssertTrue(sim.riskDates.contains(date(10)))
    }

    // 第 151 轮：stress = 收入延迟 7 天 + 一次性冲击；upside = 收入 +5%、可变支出 −10%。
    func testScenariosApplyAssumptionsHonestly() {
        let events = [event(.income, day: 5, yuan: 10_000, label: "工资", source: .incomeModel)]
        let set = EventBasedCashflowSimulator.scenarios(
            openingCashMinor: 12_000_00, events: events, variableDailyMinor: 300_00, bufferMinor: 5_000_00,
            horizonDays: 30, from: start, calendar: calendar,
            stress: .init(incomeDelayDays: 7, expenseShockMinor: 3_000_00, expenseShockOnDay: 12),
            upside: .init(incomeDeltaPercent: 5, variableSpendDeltaPercent: -10)
        )
        XCTAssertEqual(set.map(\.kind), [.base, .stress, .upside])
        // base：第 5 天到账；stress：第 12 天到账且当天还要多付 3000
        let opening: Int64 = 12_000_00
        let income: Int64 = 10_000_00
        let baseDaily: Int64 = 300_00
        let baseDay5: Int64 = opening + income - 5 * baseDaily
        let stressDay5: Int64 = opening - 5 * baseDaily
        let shock: Int64 = 3_000_00
        let stressDay12: Int64 = opening + income - 12 * baseDaily - shock
        let upsideIncome: Int64 = 10_500_00
        let upsideDaily: Int64 = 270_00
        let upsideDay5: Int64 = opening + upsideIncome - 5 * upsideDaily
        XCTAssertEqual(set[0].simulation.points[5].balanceMinor, baseDay5)
        XCTAssertEqual(set[1].simulation.points[5].balanceMinor, stressDay5, "stress：收入还没到")
        XCTAssertEqual(set[1].simulation.points[12].balanceMinor, stressDay12, "第 12 天：到账 − 冲击")
        // upside：收入 ×1.05，可变 ×0.9
        XCTAssertEqual(set[2].simulation.points[5].balanceMinor, upsideDay5)
        XCTAssertTrue(set[1].assumptions.explanation.contains("7"), "假设要用人话写出来：\(set[1].assumptions.explanation)")
        XCTAssertTrue(set[1].assumptions.explanation.contains("3,000") || set[1].assumptions.explanation.contains("3000"))
    }

    // 第 152 轮：证据行——每个日期化事件一行，假设一行；用户能看到"这笔钱哪天走"。
    func testEvidenceLinesListDatedEvents() {
        let events = [event(.debtPayment, day: 10, yuan: 4_823, label: "房贷", source: .liability(AccountID()))]
        let sim = EventBasedCashflowSimulator.simulate(
            openingCashMinor: 50_000_00, events: events, assumptions: .base,
            variableDailyMinor: 100_00, bufferMinor: 0, horizonDays: 30, from: start, calendar: calendar
        )
        XCTAssertTrue(sim.evidence.contains { $0.contains("11-11") && $0.contains("房贷") && $0.contains("4,823") },
                      "\(sim.evidence)")
        XCTAssertTrue(sim.evidence.contains { $0.contains("每天") && $0.contains("100") }, "\(sim.evidence)")
    }

    // 第 153 轮：可变支出为 0（全是固定支出）也能算；事件在起点之前的不计。
    func testIgnoresPastEventsAndHandlesZeroVariable() {
        let past = CashflowEvent(date: date(-3), kind: .income, amountMinor: 9_999_00, label: "过去的", source: .user)
        let sim = EventBasedCashflowSimulator.simulate(
            openingCashMinor: 1_000_00, events: [past, event(.obligation, day: 2, yuan: 400, label: "话费")],
            assumptions: .base, variableDailyMinor: 0, bufferMinor: nil, horizonDays: 5, from: start, calendar: calendar
        )
        XCTAssertEqual(sim.endBalanceMinor, 600_00)
        XCTAssertEqual(sim.riskDates, [], "没有缓冲线就没有风险日")
    }
}
