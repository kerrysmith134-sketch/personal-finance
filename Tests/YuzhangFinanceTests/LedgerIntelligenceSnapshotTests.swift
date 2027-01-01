import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 审计 P1-1「Financial State Engine 统一快照与增量计算」。
///
/// `LedgerIntelligenceSnapshot` 把收入 / 支出结构 / 承诺 / 三条现金路径 / 风险 / 多目标绑成一份，
/// 带账本版本与完整性。性质：**全量重建 ≡ 增量追加**；健康分级跟随最严重的风险。
final class LedgerIntelligenceSnapshotTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 11, day: 1, hour: 12))! }
    private let salary = CategoryRecord(name: "工资", kind: .income)
    private let food = CategoryRecord(name: "餐饮", kind: .expense)

    private var fixedNow: Date { reference.addingTimeInterval(3_600) }

    /// 60 天：每 4 天一笔 3,000 收入 + 每天 80…150 支出。
    private func ledger(days: Int) -> [Transaction] {
        var txs: [Transaction] = []
        for d in 0..<days {
            let day = calendar.date(byAdding: .day, value: -d, to: reference)!
            if d % 4 == 0 {
                txs.append(Transaction(accountID: AccountID(), type: .income, amount: Money(unchecked: 3_000_00, currency: cny),
                                       occurredAt: day.addingTimeInterval(-3_600), categoryID: salary.id, source: .manual))
            }
            txs.append(Transaction(accountID: AccountID(), type: .expense, amount: Money(unchecked: (80 + Int64(d % 8) * 10) * 100, currency: cny),
                                   occurredAt: day.addingTimeInterval(-7_200), categoryID: food.id, source: .manual))
        }
        return txs
    }

    private func context(goals: [GoalProgress] = [], liquid: Int64 = 30_000_00) -> LedgerIntelligenceSnapshot.Context {
        LedgerIntelligenceSnapshot.Context(
            categories: [salary, food], plans: [], goals: goals, liabilities: [],
            liquidMinor: liquid, bufferMinor: 5_000_00, horizonDays: 60
        )
    }

    // 第 174 轮（核心性质）：build(全量) ≡ build(前半).appending(后半)。
    func testIncrementalAppendEqualsFullRebuild() {
        let txs = ledger(days: 60)
        let full = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: txs, currency: cny, calendar: calendar),
            context: context(), ledgerVersion: 99, reference: reference, now: fixedNow
        )
        let firstHalf = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: Array(txs.prefix(37)), currency: cny, calendar: calendar),
            context: context(), ledgerVersion: 42, reference: reference, now: fixedNow
        )
        let incremental = firstHalf.appending(Array(txs.dropFirst(37)), ledgerVersion: 99)
        XCTAssertEqual(incremental.meta.ledgerVersion, 99)
        XCTAssertEqual(incremental.aggregates, full.aggregates)
        XCTAssertEqual(incremental.income, full.income)
        XCTAssertEqual(incremental.expense, full.expense)
        XCTAssertEqual(incremental.commitments, full.commitments)
        XCTAssertEqual(incremental.scenarios, full.scenarios)
        XCTAssertEqual(incremental.risks, full.risks)
        XCTAssertEqual(incremental.health, full.health)
    }

    // 第 175 轮：版本、世代、完整性都绑在快照上；有坏行 → degraded → 不能当确定性结论。
    func testSnapshotBindsVersionAndCompleteness() {
        let agg = LedgerAggregates(transactions: ledger(days: 40), currency: cny, calendar: calendar)
        let clean = LedgerIntelligenceSnapshot.build(
            aggregates: agg, context: context(), ledgerVersion: 7, ledgerGeneration: 3, reference: reference
        )
        XCTAssertEqual(clean.meta.ledgerVersion, 7)
        XCTAssertEqual(clean.meta.ledgerGeneration, 3)
        XCTAssertEqual(clean.meta.completeness, .complete)
        XCTAssertTrue(clean.isTrustworthy)
        XCTAssertEqual(clean.meta.modelVersion, LedgerIntelligenceSnapshot.modelVersion)

        var integrity = LedgerIntegritySummary()
        integrity.skippedTransactions = 2
        let degraded = LedgerIntelligenceSnapshot.build(
            aggregates: agg, context: context(), ledgerVersion: 7, integrity: integrity, reference: reference
        )
        XCTAssertEqual(degraded.meta.completeness, .degraded)
        XCTAssertFalse(degraded.isTrustworthy)
    }

    // 第 176 轮：现金流事件里有日期化的预期收入（规律收入才给）；三条路径齐全。
    func testScenariosCarryDatedIncomeAndCommitments() {
        let snapshot = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: ledger(days: 60), currency: cny, calendar: calendar),
            context: context(), ledgerVersion: 1, reference: reference
        )
        XCTAssertEqual(snapshot.scenarios.map(\.kind), [.base, .stress, .upside])
        XCTAssertTrue(snapshot.commitments.contains { $0.kind == .income }, "\(snapshot.commitments)")
        XCTAssertTrue(snapshot.commitments.allSatisfy { $0.date > reference })
        XCTAssertTrue(snapshot.scenarios[0].simulation.points.count == 61, "60 天视界含起点 61 个点")
        XCTAssertEqual(snapshot.scenarios[1].assumptions.incomeDelayDays, 7)
        XCTAssertGreaterThan(snapshot.scenarios[1].assumptions.expenseShockMinor, 0, "压力冲击取用户自己的最大单日支出")
    }

    // 第 177 轮：健康分级跟随最严重的风险；健康账本说"没有发现风险"；数据不足如实标。
    func testHealthFollowsWorstRisk() {
        let healthy = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: ledger(days: 60), currency: cny, calendar: calendar),
            context: context(), ledgerVersion: 1, reference: reference
        )
        XCTAssertEqual(healthy.health.level, .healthy, "\(healthy.risks.map(\.title))")
        XCTAssertEqual(healthy.risks.filter { $0.severity == .high || $0.severity == .medium }, [])

        let broke = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: ledger(days: 60), currency: cny, calendar: calendar),
            context: context(liquid: 500_00), ledgerVersion: 1, reference: reference
        )
        XCTAssertEqual(broke.health.level, .atRisk)
        XCTAssertTrue(broke.health.reasons.contains { $0.contains("现金") }, "\(broke.health.reasons)")

        let fresh = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: ledger(days: 6), currency: cny, calendar: calendar),
            context: context(liquid: 50_000_00), ledgerVersion: 1, reference: reference
        )
        XCTAssertEqual(fresh.health.level, .unknownLevel, "收入不足 3 笔且支出不满一个月")
    }

    // 第 178 轮：多目标计划用"规律收入月均 − 月均支出"做容量；收入不规律时容量为 0（不编）。
    func testGoalCapacityComesFromRegularIncomeOnly() {
        let goal = GoalDefinition(name: "旅行", targetMinor: 12_000_00, currency: cny, deadline: nil, createdAt: reference)
        let progress = GoalProgress(
            goal: goal, savedMinor: 0, remainingMinor: 12_000_00, percent: 0,
            requiredMonthlyMinor: 1_000_00, projectedNetPaceMonthlyMinor: nil, status: .onTrack
        )
        let regular = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: ledger(days: 60), currency: cny, calendar: calendar),
            context: context(goals: [progress]), ledgerVersion: 1, reference: reference
        )
        XCTAssertNotNil(regular.goalPlan)
        XCTAssertGreaterThan(regular.goalPlan?.monthlyCapacityMinor ?? 0, 0, "每 4 天 3,000 = 月 22,800，支出月约 3,900")

        let sparse = LedgerIntelligenceSnapshot.build(
            aggregates: LedgerAggregates(transactions: Array(ledger(days: 60).prefix(2)), currency: cny, calendar: calendar),
            context: context(goals: [progress]), ledgerVersion: 1, reference: reference
        )
        XCTAssertEqual(sparse.goalPlan?.monthlyCapacityMinor, 0)
        XCTAssertFalse(sparse.goalPlan?.feasible ?? true)
    }
}
