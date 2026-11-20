import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C12-B：负债快照 / 组合 / 还债规划（确定性、可解释）。
final class LiabilityEngineTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private let now = Date(timeIntervalSince1970: 1_795_000_000) // 2026-11-20 前后（见断言）

    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d))!
    }

    private func terms(
        limit: Int64? = 1_000_000, apr: Int = 1824,
        statementDay: Int? = 5, dueDay: Int? = 25,
        minBps: Int? = 1000, minFloor: Int64? = nil
    ) -> LiabilityTerms {
        LiabilityTerms(
            accountID: AccountID(), kind: .creditCard,
            creditLimitMinor: limit, aprBps: apr,
            statementDay: statementDay, dueDay: dueDay,
            minimumPaymentBps: minBps, minimumPaymentMinor: minFloor,
            createdAt: date(2026, 1, 1)
        )
    }

    func testCreditCardSnapshot() {
        let ref = date(2026, 11, 20)
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(), balanceMinor: -500_000, now: ref, calendar: calendar
        )
        XCTAssertEqual(snapshot.outstandingMinor, 500_000)
        XCTAssertEqual(snapshot.availableCreditMinor, 500_000)
        XCTAssertEqual(snapshot.utilization ?? -1, 0.5, accuracy: 0.0001)
        XCTAssertEqual(snapshot.minimumPaymentDueMinor, 50_000, "10% 最低还款")
        XCTAssertEqual(snapshot.estimatedMonthlyInterestMinor, 7_600, "18.24% 年化 / 12")
        let period = try? XCTUnwrap(snapshot.statementPeriod)
        XCTAssertEqual(period?.start, date(2026, 11, 5))
        XCTAssertEqual(period?.end, date(2026, 12, 5))
        XCTAssertTrue(period?.contains(ref) ?? false)
        XCTAssertEqual(snapshot.paymentDueDate, date(2026, 11, 25), "还款日晚于账单日 → 同月")
    }

    func testDueDateMovesToNextMonthWhenBeforeStatementDay() {
        let ref = date(2026, 11, 20)
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(statementDay: 10, dueDay: 3), balanceMinor: -100_000,
            now: ref, calendar: calendar
        )
        XCTAssertEqual(snapshot.paymentDueDate, date(2026, 12, 3))
    }

    func testPositiveBalanceIsNotDebt() {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(), balanceMinor: 20_000, now: date(2026, 11, 20), calendar: calendar
        )
        XCTAssertEqual(snapshot.outstandingMinor, 0)
        XCTAssertEqual(snapshot.minimumPaymentDueMinor, 0)
        XCTAssertEqual(snapshot.estimatedMonthlyInterestMinor, 0)
    }

    func testNoLimitGivesNoAvailableCredit() {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(limit: nil, statementDay: nil, dueDay: nil),
            balanceMinor: -300_000, now: date(2026, 11, 20), calendar: calendar
        )
        XCTAssertNil(snapshot.availableCreditMinor)
        XCTAssertNil(snapshot.utilization)
        XCTAssertNil(snapshot.statementPeriod)
        XCTAssertNil(snapshot.paymentDueDate)
    }

    func testPortfolioAggregatesAndWeightedAPR() throws {
        let first = terms(limit: 1_000_000, apr: 1800)
        let second = terms(limit: 2_000_000, apr: 600)
        let portfolio = LiabilityEngine.portfolio(
            terms: [first, second],
            balances: [first.accountID: -500_000, second.accountID: -1_500_000],
            now: date(2026, 11, 20), calendar: calendar
        )
        XCTAssertEqual(portfolio.totalOutstandingMinor, 2_000_000)
        XCTAssertEqual(portfolio.totalCreditLimitMinor, 3_000_000)
        XCTAssertEqual(portfolio.totalMinimumPaymentMinor, 200_000, "10% × 2000000")
        // 加权 APR = (500000×1800 + 1500000×600)/2000000 = 900
        XCTAssertEqual(portfolio.weightedAPRBps, 900)
        XCTAssertTrue(portfolio.headline.contains("未还合计"))
    }

    func testAnnualFeeIsAmortizedIntoMonthlyCost() {
        let ref = date(2026, 11, 20)
        var item = terms()
        item = LiabilityTerms(
            accountID: item.accountID, kind: .creditCard,
            creditLimitMinor: item.creditLimitMinor, aprBps: item.aprBps,
            statementDay: item.statementDay, dueDay: item.dueDay,
            minimumPaymentBps: item.minimumPaymentBps,
            minimumPaymentMinor: item.minimumPaymentMinor,
            annualFeeMinor: 1_200, originationFeeMinor: 5_000,
            createdAt: item.createdAt
        )
        let snapshot = LiabilityEngine.snapshot(
            terms: item, balanceMinor: -500_000, now: ref, calendar: calendar
        )
        XCTAssertEqual(snapshot.estimatedMonthlyFeeMinor, 100, "年费 1200 分 → 月 100 分")
        let portfolio = LiabilityEngine.portfolio(
            terms: [item], balances: [item.accountID: -500_000], now: ref, calendar: calendar
        )
        XCTAssertEqual(portfolio.totalEstimatedMonthlyFeeMinor, 100)
    }

    func testNoAnnualFeeMeansZeroMonthlyFee() {
        let snapshot = LiabilityEngine.snapshot(
            terms: terms(), balanceMinor: -500_000,
            now: date(2026, 11, 20), calendar: calendar
        )
        XCTAssertEqual(snapshot.estimatedMonthlyFeeMinor, 0)
    }

    func testPortfolioDoesNotMixCurrencies() {
        let ref = date(2026, 11, 20)
        let cny = terms(limit: 1_000_000, apr: 1800)
        let usd = terms(limit: nil, apr: 900)
        let portfolio = LiabilityEngine.portfolio(
            terms: [cny, usd],
            balances: [cny.accountID: -500_000, usd.accountID: -100_000],
            now: ref, calendar: calendar,
            currencies: [usd.accountID: CurrencyCode(unchecked: "USD")]
        )
        XCTAssertEqual(portfolio.totalOutstandingMinor, 500_000, "合计只含本币")
        XCTAssertEqual(portfolio.foreignOutstanding[CurrencyCode(unchecked: "USD")], 100_000)
        XCTAssertTrue(portfolio.headline.contains("外币"), portfolio.headline)
    }

    // MARK: - 还债规划

    private func input(_ outstanding: Int64, apr: Int, minimum: Int64) -> DebtPayoffInput {
        DebtPayoffInput(
            accountID: AccountID(), outstandingMinor: outstanding,
            aprBps: apr, minimumPaymentMinor: minimum
        )
    }

    func testEmptyLiabilitiesIsDone() {
        let plan = DebtPayoffPlanner.plan(
            liabilities: [], monthlyBudgetMinor: 10_000, strategy: .snowball
        )
        XCTAssertTrue(plan.feasible)
        XCTAssertEqual(plan.months, 0)
    }

    func testBudgetBelowMinimumsIsInfeasibleAndHonest() {
        let a = input(100_000, apr: 0, minimum: 50_000)
        let b = input(100_000, apr: 0, minimum: 50_000)
        let plan = DebtPayoffPlanner.plan(
            liabilities: [a, b], monthlyBudgetMinor: 60_000, strategy: .avalanche
        )
        XCTAssertFalse(plan.feasible)
        XCTAssertNil(plan.months)
        XCTAssertTrue(plan.note.contains("最低还款"), plan.note)
    }

    func testAvalanchePaysHighAPRFirst() {
        let smallLowAPR = input(50_000, apr: 0, minimum: 1_000)
        let bigHighAPR = input(500_000, apr: 1_800, minimum: 10_000)
        let plan = DebtPayoffPlanner.plan(
            liabilities: [smallLowAPR, bigHighAPR], monthlyBudgetMinor: 60_000,
            strategy: .avalanche
        )
        XCTAssertEqual(plan.order.first, bigHighAPR.accountID)
        XCTAssertTrue(plan.feasible)
        XCTAssertNotNil(plan.months)
        XCTAssertGreaterThan(plan.totalInterestMinor, 0)
    }

    func testSnowballPaysSmallestBalanceFirst() {
        let small = input(50_000, apr: 1_800, minimum: 1_000)
        let big = input(500_000, apr: 300, minimum: 10_000)
        let plan = DebtPayoffPlanner.plan(
            liabilities: [big, small], monthlyBudgetMinor: 60_000, strategy: .snowball
        )
        XCTAssertEqual(plan.order.first, small.accountID)
        XCTAssertTrue(plan.feasible)
    }

    func testZeroBudgetIsInfeasible() {
        let plan = DebtPayoffPlanner.plan(
            liabilities: [input(100_000, apr: 0, minimum: 0)],
            monthlyBudgetMinor: 0, strategy: .snowball
        )
        XCTAssertFalse(plan.feasible)
    }
}
