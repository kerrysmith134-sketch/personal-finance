import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 审计 P1-3「Income Intelligence」+ P1-4「Expense Intelligence」+ P1-1「统一快照与增量」。
///
/// 纪律：样本不够就说"还看不出来"（2 笔收入不给月均）；周咖啡是习惯不是义务（不算固定承诺）；
/// 登记的计划与检测出的周期同额不重复计；数字全部可由测试复算。
final class IncomeExpenseIntelligenceTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    /// 2026-11-01 12:00（周日）。
    private var reference: Date { date(2026, 11, 1, 12) }
    private func date(_ y: Int, _ m: Int, _ d: Int, _ h: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: h))!
    }
    private let salary = CategoryRecord(name: "工资", kind: .income)
    private let side = CategoryRecord(name: "兼职", kind: .income)

    private func tx(_ type: TransactionType, _ yuan: Int64, at date: Date, category: CategoryRecord? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type, amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: date, categoryID: category?.id, source: .manual
        )
    }
    private func merchantTx(_ type: TransactionType, _ yuan: Int64, at date: Date, merchant: MerchantID, category: CategoryRecord? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type, amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: date, merchantID: merchant, categoryID: category?.id, source: .manual
        )
    }

    private func aggregates(_ txs: [Transaction]) -> LedgerAggregates {
        LedgerAggregates(transactions: txs, currency: cny, calendar: calendar)
    }

    /// 连续 `count` 个月、每月 `day` 号一笔 `yuan`（最近一笔在 reference 所在月的上月）。
    private func salaries(_ yuan: Int64, count: Int, category: CategoryRecord? = nil, day: Int = 5, ending: Int = 202610) -> [Transaction] {
        (0..<count).map { i in
            let month = ending - i
            let (y, m) = month >= 202601 ? (month / 100, month % 100) : (2025, month - 202500 + 12)
            return tx(.income, yuan, at: date(y, m, day), category: category ?? salary)
        }
    }

    // MARK: 收入

    // 第 163 轮：工资流 → 规律、单一来源、月均 ≈ 20,000；5 笔不给趋势。
    func testSalaryStreamIsRegular() {
        let result = IncomeIntelligenceEngine.analyze(
            aggregates: aggregates(salaries(20_000, count: 5)), categories: [salary], reference: reference
        )
        XCTAssertEqual(result.occurrences, 5)
        XCTAssertEqual(result.regularity, .regular)
        XCTAssertEqual(Double(result.monthlyAverageMinor ?? 0), 20_000_00, accuracy: 400_00, "\(result.monthlyAverageMinor.map { "\($0)" } ?? "nil")")
        XCTAssertEqual(result.sources.map(\.label), ["工资"])
        XCTAssertEqual(result.sources[0].share, 1.0, accuracy: 0.001)
        XCTAssertEqual(result.sources[0].regularity, .regular)
        XCTAssertNil(result.trendPercent, "5 笔不足 6，不给趋势")
        XCTAssertNotNil(result.nextExpectedAt)
        XCTAssertTrue(result.evidence.contains { $0.contains("规律") }, "\(result.evidence)")
    }

    // 第 164 轮：多来源按份额排序；各来源有自己的规律判断（兼职忽多忽少 → 不规律）。
    func testMultipleSourcesAreRankedWithOwnRegularity() {
        let freelance = [
            tx(.income, 3_000, at: date(2026, 8, 10), category: side),
            tx(.income, 9_000, at: date(2026, 9, 20), category: side),
            tx(.income, 1_500, at: date(2026, 10, 25), category: side),
        ]
        let result = IncomeIntelligenceEngine.analyze(
            aggregates: aggregates(salaries(20_000, count: 5) + freelance), categories: [salary, side], reference: reference
        )
        XCTAssertEqual(result.sources.map(\.label), ["工资", "兼职"])
        XCTAssertEqual(result.sources[0].share, 100_000.0 / 113_500.0, accuracy: 0.001)
        XCTAssertEqual(result.sources[1].totalMinor, 13_500_00)
        XCTAssertEqual(result.sources[0].regularity, .regular)
        XCTAssertEqual(result.sources[1].regularity, .irregular)
        XCTAssertTrue(result.evidence.contains { $0.contains("主要来源：工资（88%）") }, "\(result.evidence)")
    }

    // 第 165 轮：忽高忽低、间隔乱 → 不规律，不给下次到账日期（那是编的）。
    func testIrregularIncomeHasNoNextDate() {
        let incomes = [
            tx(.income, 5_000, at: date(2026, 7, 1)),
            tx(.income, 20_000, at: date(2026, 7, 20)),
            tx(.income, 3_000, at: date(2026, 10, 1)),
            tx(.income, 12_000, at: date(2026, 10, 5)),
        ]
        let result = IncomeIntelligenceEngine.analyze(aggregates: aggregates(incomes), categories: [salary], reference: reference)
        XCTAssertEqual(result.regularity, .irregular)
        XCTAssertNil(result.nextExpectedAt)
        XCTAssertTrue(result.evidence.contains { $0.contains("不规律") }, "\(result.evidence)")
    }

    // 第 166 轮：只有 2 笔 → 样本不足、不给月均（禁假精确）。
    func testTwoIncomesAreInsufficient() {
        let result = IncomeIntelligenceEngine.analyze(
            aggregates: aggregates(salaries(20_000, count: 2)), categories: [salary], reference: reference
        )
        XCTAssertEqual(result.regularity, .insufficientData)
        XCTAssertNil(result.monthlyAverageMinor)
        XCTAssertTrue(result.isInsufficient)
        XCTAssertTrue(result.evidence.contains { $0.contains("2 笔") }, "\(result.evidence)")
    }

    // 第 167 轮：≥6 笔给趋势——最近 3 笔均值相对之前 3 笔的变化。
    func testTrendNeedsSixAndReportsChange() {
        let raised = salaries(20_000, count: 3, ending: 202610) + salaries(15_000, count: 3, ending: 202607)
        let result = IncomeIntelligenceEngine.analyze(aggregates: aggregates(raised), categories: [salary], reference: reference)
        XCTAssertEqual(result.trendPercent ?? 0, 33.333, accuracy: 0.01)
        XCTAssertTrue(result.evidence.contains { $0.contains("多 33%") }, "\(result.evidence)")
    }

    // MARK: 支出

    private func plan(_ name: String, _ yuan: Int64, day: Int, category: CategoryRecord?) -> RecurringPlan {
        RecurringPlan(
            name: name, amountMinor: yuan * 100, currency: cny, categoryID: category?.id, accountID: nil,
            cadence: .monthly(day: day), nextDueAt: calendar.date(byAdding: .month, value: 1, to: date(2026, 10, day, 0))!,
            isPaused: false, note: nil, createdAt: reference
        )
    }
    private let housing = CategoryRecord(name: "居住", kind: .expense)
    private let subscription = CategoryRecord(name: "订阅", kind: .expense)
    private let food = CategoryRecord(name: "餐饮", kind: .expense)

    /// 三个月的账：房贷 + 订阅 + 每月数额不同的可变支出（避免被识别成周期）。
    private func structuredLedger() -> ([Transaction], [RecurringPlan], [MerchantID: String]) {
        let loanMerchant = MerchantID(), netflixMerchant = MerchantID()
        var txs: [Transaction] = []
        let months: [(Int, Int64)] = [(8, 2_000), (9, 2_600), (10, 1_400)]
        for (month, variable) in months {
            txs.append(merchantTx(.expense, 4_823, at: date(2026, month, 10), merchant: loanMerchant, category: housing))
            txs.append(merchantTx(.expense, 1_500, at: date(2026, month, 3), merchant: netflixMerchant, category: subscription))
            txs.append(tx(.expense, variable, at: date(2026, month, 15), category: food))
        }
        let plans = [plan("房贷", 4_823, day: 10, category: housing), plan("Netflix", 1_500, day: 3, category: subscription)]
        return (txs, plans, [loanMerchant: "房贷", netflixMerchant: "Netflix"])
    }

    // 第 168 轮：固定承诺 / 订阅类 / 可变 三段拆开；登记计划与同额周期不重复计。
    func testStructureSplitsCommitmentsAndVariable() {
        let (txs, plans, names) = structuredLedger()
        let series = RecurringEngine.detect(transactions: txs, categories: [housing, subscription, food], currency: cny, reference: reference)
        XCTAssertEqual(series.count, 2, "房贷与 Netflix 都会被识别成周期")
        let expense = ExpenseIntelligenceEngine.analyze(
            aggregates: aggregates(txs), categories: [housing, subscription, food], plans: plans, series: series,
            merchantNames: names, reference: reference
        )
        XCTAssertEqual(expense.commitments.map(\.label), ["房贷", "Netflix"], "\(expense.commitments)")
        XCTAssertEqual(expense.commitments.map(\.isDeclared), [true, true], "同额的检测周期不重复计")
        XCTAssertEqual(expense.committedMonthlyMinor, 6_323_00)
        XCTAssertEqual(expense.cancellableMonthlyMinor, 1_500_00, "Netflix 分类是订阅 → 可取消；房贷是合同类")
        XCTAssertEqual(expense.commitments[0].flexibility, .contractual)
        // 观察窗：8-03 → 11-01 12:00 = 90.5 天 = 2.973 个月；总支出 3×(4,823+1,500)+6,000 = 24,969
        XCTAssertEqual(Double(expense.monthlyExpenseMinor ?? 0), 24_969_00 / 2.973, accuracy: 100_00, "\(expense.monthlyExpenseMinor.map { "\($0)" } ?? "nil")")
        XCTAssertEqual(Double(expense.variableMonthlyMinor ?? 0), 24_969_00 / 2.973 - 6_323_00, accuracy: 150_00)
        XCTAssertEqual(expense.fixedShare ?? 0, 6_323.0 / (24_969.0 / 2.973), accuracy: 0.02)
        XCTAssertEqual(expense.cycles.map(\.cadence), [.monthly, .monthly])
        XCTAssertTrue(expense.evidence.contains { $0.contains("订阅类 ¥1,500 是可以取消") }, "\(expense.evidence)")
    }

    // 第 169 轮：没有登记计划时，月付以上的检测周期补位为固定承诺；周付习惯只算周期。
    func testDetectedMonthlySeriesCountsWhenNoPlan() {
        let gym = MerchantID()
        var txs = (0..<4).map { merchantTx(.expense, 199, at: calendar.date(byAdding: .month, value: -$0, to: date(2026, 10, 20))!, merchant: gym, category: subscription) }
        let coffee = MerchantID()
        txs += (0..<4).map { merchantTx(.expense, 30, at: calendar.date(byAdding: .day, value: -7 * $0, to: date(2026, 10, 25))!, merchant: coffee, category: food) }
        txs += (1...30).map { tx(.expense, 40 + Int64($0 % 7), at: calendar.date(byAdding: .day, value: -$0, to: reference)!, category: food) }
        let series = RecurringEngine.detect(transactions: txs, categories: [subscription, food], currency: cny, reference: reference)
        let expense = ExpenseIntelligenceEngine.analyze(
            aggregates: aggregates(txs), categories: [subscription, food], plans: [], series: series,
            merchantNames: [gym: "健身房", coffee: "瑞幸"], reference: reference
        )
        XCTAssertEqual(expense.commitments.map(\.label), ["健身房"], "\(expense.commitments)")
        XCTAssertFalse(expense.commitments[0].isDeclared)
        XCTAssertEqual(expense.commitments[0].flexibility, .cancellable)
        XCTAssertEqual(expense.cycles.map(\.cadence).sorted { $0.rawValue < $1.rawValue }, [.monthly, .weekly])
    }

    // 第 170 轮：最近 30 天的异常日被点名（金额如实）。
    func testAnomaliesSurfaceInCurrentWindow() {
        var txs: [Transaction] = []
        for d in 1...21 {
            let day = calendar.date(byAdding: .day, value: -d, to: reference)!
            if d == 21 { txs.append(tx(.expense, 3_000, at: day, category: food)); continue }
            txs.append(tx(.expense, 120 + Int64(d % 5) * 10, at: day, category: food))
        }
        let expense = ExpenseIntelligenceEngine.analyze(
            aggregates: aggregates(txs), categories: [food], plans: [], series: [], reference: reference
        )
        XCTAssertEqual(expense.anomalies.count, 1, "\(expense.anomalies)")
        XCTAssertEqual(expense.anomalies.first?.amountMinor, 3_000_00)
        XCTAssertTrue(expense.evidence.contains { $0.contains("1 天花得明显多于平时") }, "\(expense.evidence)")
    }

    // 第 171 轮：退款抵减月均；空账本如实说"还没有"。
    func testRefundsReduceExpenseAndEmptyLedgerIsHonest() {
        var txs = (1...30).map { tx(.expense, 100, at: calendar.date(byAdding: .day, value: -$0, to: reference)!, category: food) }
        txs.append(tx(.refund, 500, at: calendar.date(byAdding: .day, value: -3, to: reference)!))
        let withRefund = ExpenseIntelligenceEngine.analyze(
            aggregates: aggregates(txs), categories: [food], plans: [], series: [], reference: reference
        )
        // 3,000 − 500 = 2,500；观察 30.5 天 = 1.0016 个月 → 2,496
        XCTAssertEqual(Double(withRefund.monthlyExpenseMinor ?? 0), 2_496_00, accuracy: 20_00, "\(withRefund.monthlyExpenseMinor.map { "\($0)" } ?? "nil")")

        let empty = ExpenseIntelligenceEngine.analyze(aggregates: aggregates([]), categories: [], plans: [], series: [], reference: reference)
        XCTAssertFalse(empty.hasEnoughData)
        XCTAssertNil(empty.monthlyExpenseMinor)
        XCTAssertNil(empty.fixedShare)
        XCTAssertEqual(empty.committedMonthlyMinor, 0)
        XCTAssertTrue(empty.evidence.contains { $0.contains("还没有支出记录") }, "\(empty.evidence)")
    }

    // MARK: 聚合：增量 ≡ 全量

    // 第 172 轮（核心性质）：全量(旧+新) == 增量(全量(旧), 新)。
    func testIncrementalAggregatesEqualFullRebuild() {
        var txs = salaries(20_000, count: 3)
        txs += (1...40).map { tx(.expense, 80 + Int64($0 % 9) * 15, at: calendar.date(byAdding: .day, value: -$0, to: reference)!, category: food) }
        let full = aggregates(txs)
        let incremental = aggregates(Array(txs.prefix(31))).appending(Array(txs.dropFirst(31)))
        XCTAssertEqual(full, incremental)
        XCTAssertEqual(full.transactionCount, 43)
        XCTAssertEqual(full.incomes.count, 3)
        XCTAssertEqual(full.expenses.count, 40)
        XCTAssertEqual(full.observedMonths(reference: reference), incremental.observedMonths(reference: reference))
        XCTAssertEqual(aggregates([]).observedMonths(reference: reference), nil)
    }

    // 第 173 轮：无法折算的外币交易被计数并排除（不猜汇率）。
    func testForeignWithoutSnapshotIsExcludedNotGuessed() {
        let foreign = Transaction(
            accountID: AccountID(), type: .expense, amount: Money(unchecked: 1_200, currency: .jpy),
            occurredAt: date(2026, 10, 2), source: .manual
        )
        let agg = aggregates([foreign, tx(.expense, 100, at: date(2026, 10, 3), category: food)])
        XCTAssertEqual(agg.transactionCount, 2)
        XCTAssertEqual(agg.excludedCount, 1)
        XCTAssertEqual(agg.expenses.count, 1)
    }
}
