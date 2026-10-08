import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// P1 能力 + What-if/规划 + 主动干预 + FX 缓存。
final class P1EnginesTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }
    private func date(_ month: Int, _ day: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: hour))!
    }
    private func tx(_ type: TransactionType, _ yuan: Int64, _ month: Int, _ day: Int) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: yuan * 100, currency: cny),
                    occurredAt: date(month, day), source: .manual)
    }

    // MARK: IncomeModel

    func testSalaryCadenceDetected() {
        var txs: [Transaction] = []
        for (month, day) in [(7, 10), (8, 10), (9, 10), (10, 10)] {
            txs.append(tx(.income, 30_000, month, day)) // 每 30/31 天，金额恒定
        }
        let model = IncomeModelEngine.model(transactions: txs, currency: cny, reference: reference)
        XCTAssertNotNil(model)
        XCTAssertEqual(model?.reliability, .salary)
        XCTAssertEqual(model?.medianIntervalDays, 31)
        // 下次发薪 = 10-10 + 31 天 ≈ 11-10
        let expected = calendar.date(from: DateComponents(year: 2026, month: 11, day: 10, hour: 12))!
        XCTAssertEqual(model!.nextExpectedAt.timeIntervalSince1970, expected.timeIntervalSince1970, accuracy: 86_400)
    }

    func testIrregularIncomeNotModeled() {
        let txs = [tx(.income, 100, 7, 1), tx(.income, 9_000, 8, 15), tx(.income, 500, 9, 2)]
        XCTAssertNil(IncomeModelEngine.model(transactions: txs, currency: cny, reference: reference))
    }

    // MARK: LifeEventDetector

    func testLargeSingleExpenseAndRegimeShift() {
        var txs: [Transaction] = []
        for month in 7...9 { for day in 1...30 { txs.append(tx(.expense, 100, month, day)) } } // 日均 100
        for day in 1...19 { txs.append(tx(.expense, 300, 10, day)) }                           // 近 30 天日均 300（+200%）
        txs.append(tx(.expense, 9_800, 10, 15))                                                // 大额单笔

        let events = LifeEventDetector.detect(transactions: txs, income: nil, reference: reference, currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        XCTAssertTrue(events.contains { $0.kind == .largeSingleExpense }, "events: \(events.map(\.headline))")
        XCTAssertTrue(events.contains { $0.kind == .spendingRegimeShift })
    }

    func testIncomeGapDetected() {
        var txs: [Transaction] = []
        for (month, day) in [(7, 10), (8, 10), (9, 10), (10, 10)] { txs.append(tx(.income, 30_000, month, day)) }
        for month in 7...9 { for day in 1...30 { txs.append(tx(.expense, 100, month, day)) } }
        for day in 1...19 { txs.append(tx(.expense, 100, 10, day)) }
        let income = IncomeModelEngine.model(transactions: txs, currency: cny, reference: reference)!
        // 下次发薪 11-10 在未来 → 无断档
        XCTAssertTrue(LifeEventDetector.detect(transactions: txs, income: income, reference: reference, currency: cny, timeZone: .current).allSatisfy { $0.kind != .incomeGap })
        // 把参考时间推到 12 月 → 断档 7 天以上
        let dec = calendar.date(from: DateComponents(year: 2026, month: 12, day: 20, hour: 12))!
        let events = LifeEventDetector.detect(transactions: txs, income: income, reference: dec, currency: cny, timeZone: .current)
        XCTAssertTrue(events.contains { $0.kind == .incomeGap })
    }

    // MARK: What-if / Scenario

    func testScenarioWhatIfSavings() {
        var txs: [Transaction] = []
        for month in 8...9 { for day in 1...30 { txs.append(tx(.expense, 1_000, month, day)) } }
        txs.append(tx(.income, 60_000, 9, 10))
        txs.append(tx(.income, 60_000, 10, 10)) // 近 30 天窗口内必须有收入，净节奏才为正
        let accounts = [Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 20_000_00)]
        let goal = GoalDefinition(name: "存钱", targetMinor: 5_000_000, currency: cny, deadline: nil, createdAt: date(10, 1))

        let result = ScenarioEngine.simulate(
            question: ScenarioQuestion(monthlyExpenseDeltaMinor: -1_000_00, horizonDays: 30),
            transactions: txs, accounts: accounts, goals: [goal],
            bufferMinor: 5_000_00, reference: reference, currency: cny
        )
        XCTAssertNotNil(result)
        // 每月少花 1,000 → 场景终点现金比基准高 1,000
        XCTAssertEqual(result!.scenarioEndCashMinor - result!.baseEndCashMinor, 1_000_00)
        XCTAssertNil(result!.breachDate)
        // 净节奏为正 → 目标完成天数在省 1,000 后减少
        XCTAssertNotNil(result!.goalCompletionDeltaDays)
        XCTAssertLessThan(result!.goalCompletionDeltaDays!, 0)
    }

    // MARK: Planning（Plan Drift）

    func testPlanDriftLevels() {
        let goal = GoalDefinition(name: "年底存 3 万", targetMinor: 3_000_000, currency: cny,
                                  deadline: date(12, 31), createdAt: date(10, 1))
        // 进度 60,000（落后 3 万目标），严重偏离
        let severe = PlanningEngine.plan(for: goal, transactions: [tx(.income, 1_600, 10, 2), tx(.expense, 1_000, 10, 5)], reference: reference, timeZone: .current)
        XCTAssertEqual(severe?.driftLevel, .constraintBreach, "19 天只存 600 元相对 3 万目标属于约束级偏离")

        // 进度正常：月内净存 30,000+ → on track → none
        let onTrack = PlanningEngine.plan(
            for: goal,
            transactions: [tx(.income, 40_000, 10, 2), tx(.expense, 5_000, 10, 5)],
            reference: reference, timeZone: .current
        )
        XCTAssertEqual(onTrack?.driftLevel, .noDrift)
    }

    // MARK: AutonomyPolicy

    func testAutonomyGraduatesAndDemotes() {
        var policy = AutonomyPolicy()
        XCTAssertEqual(policy.level(for: .transaction), .confirm)
        // 20 次全接受 → 升级一级（冻结阶梯 confirm 的上一级是 auto）
        for _ in 0..<20 { policy.observe(capability: .transaction, accepted: true) }
        XCTAssertEqual(policy.level(for: .transaction), .auto)
        // 显式纠正 → 立即降级
        policy.correct(capability: .transaction)
        XCTAssertEqual(policy.level(for: .transaction), .confirm)
        // 不接受率过高不升级
        for i in 0..<20 { policy.observe(capability: .transfer, accepted: i % 2 == 0) }
        XCTAssertEqual(policy.level(for: .transfer), .confirm)
    }

    // MARK: ProactiveEngine

    func testAttentionBudgetCapsCards() {
        var items: [BriefItem] = []
        for i in 0..<4 {
            items.append(BriefItem(tier: i == 0 ? .primary : .secondary, category: .spending,
                                         headline: "事件\(i)", detail: ""))
        }
        let brief = Brief(items: items, calculations: [])
        let queue = ProactiveEngine.interventions(brief: brief, planDrifts: [], lifeEvents: [], attentionCostThresholdMinor: 0)
        let cards = queue.filter { $0.channel == .inAppCard }
        XCTAssertEqual(cards.count, 2, "注意力预算：最多 2 张卡片，其余静默")
        XCTAssertFalse(queue.isEmpty)
    }

    // MARK: CachedFXProvider

    func testFXCacheAndFallback() async {
        let clock = FixedClock(Date(timeIntervalSince1970: 1_760_000_000))
        let provider = CachedFXProvider(ttl: 3600, clock: clock)
        provider.prime(0.05, from: .jpy, to: .cny)
        // 有缓存 → 直接用
        let rate1 = await provider.rate(from: .jpy, to: .cny)
        XCTAssertEqual(rate1, Decimal(string: "0.05"))
        // 缓存过期 + fetcher 失败 → 回退旧缓存
        clock.advance(by: 7_200)
        provider.setFetcher { _, _ in nil }
        let rate2 = await provider.rate(from: .jpy, to: .cny)
        XCTAssertEqual(rate2, Decimal(string: "0.05"))
        // fetcher 成功 → 刷新
        provider.setFetcher { _, _ in Decimal(string: "0.048") }
        let rate3 = await provider.rate(from: .jpy, to: .cny)
        XCTAssertEqual(rate3, Decimal(string: "0.048"))
        // 同币种恒 1
        let same = await provider.rate(from: .cny, to: .cny)
        XCTAssertEqual(same, 1)
    }
}
