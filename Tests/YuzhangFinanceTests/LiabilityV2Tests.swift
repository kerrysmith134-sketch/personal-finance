import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C12-B v2：贷款摊销表 + 信用卡本期账单视图。
final class LiabilityV2Tests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    private func date(_ y: Int, _ m: Int, _ d: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour))!
    }

    // MARK: - 摊销

    func testAmortizationPaysOffAndConservesPrincipal() {
        let schedule = LoanAmortization.schedule(
            principalMinor: 1_000_000, aprBps: 1200, monthlyPaymentMinor: 100_000
        )
        XCTAssertTrue(schedule.feasible)
        XCTAssertGreaterThan(schedule.installments.count, 1)
        let paidPrincipal = schedule.installments.reduce(Int64(0)) { $0 + $1.principalMinor }
        XCTAssertEqual(paidPrincipal, 1_000_000, "各期本金之和必须等于本金")
        XCTAssertEqual(schedule.installments.last?.remainingMinor, 0)
        XCTAssertEqual(schedule.totalInterestMinor, schedule.installments.reduce(0) { $0 + $1.interestMinor })
        XCTAssertGreaterThan(schedule.installments.first?.interestMinor ?? 0, 0)
        XCTAssertLessThanOrEqual(schedule.installments.last!.paymentMinor, 100_000)
    }

    func testAmortizationZeroAPRIsSimple() {
        let schedule = LoanAmortization.schedule(
            principalMinor: 300_000, aprBps: 0, monthlyPaymentMinor: 100_000
        )
        XCTAssertTrue(schedule.feasible)
        XCTAssertEqual(schedule.installments.count, 3)
        XCTAssertEqual(schedule.totalInterestMinor, 0)
    }

    func testAmortizationWithPaymentBelowInterestIsInfeasible() {
        // 月利率 1% → 首月利息 10,000；月供 5,000 永远还不完
        let schedule = LoanAmortization.schedule(
            principalMinor: 1_000_000, aprBps: 1200, monthlyPaymentMinor: 5_000
        )
        XCTAssertFalse(schedule.feasible)
        XCTAssertTrue(schedule.note.contains("利息"), schedule.note)
    }

    func testAmortizationRequiresPrincipalAndPayment() {
        XCTAssertTrue(LoanAmortization.schedule(
            principalMinor: 0, aprBps: 1200, monthlyPaymentMinor: 100_000
        ).feasible)
        XCTAssertFalse(LoanAmortization.schedule(
            principalMinor: 100_000, aprBps: 1200, monthlyPaymentMinor: 0
        ).feasible)
    }

    // MARK: - 本期账单

    private func transaction(
        _ type: TransactionType, account: AccountID, destination: AccountID? = nil,
        minor: Int64, at when: Date, status: FinancialStatus = .active
    ) -> Transaction {
        Transaction(
            accountID: account, destinationAccountID: destination, type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: when, source: .manual, financialStatus: status
        )
    }

    func testCycleSummaryCountsSpendRefundAndPayments() {
        let card = AccountID()
        let cash = AccountID()
        let period = DateInterval(start: date(2026, 11, 1, hour: 0), end: date(2026, 12, 1, hour: 0))
        let transactions = [
            transaction(.expense, account: card, minor: 50_000, at: date(2026, 11, 5)),
            transaction(.expense, account: card, minor: 9_999, at: date(2026, 12, 2)),   // 期外
            transaction(.refund, account: card, minor: 5_000, at: date(2026, 11, 8)),
            transaction(.transfer, account: cash, destination: card, minor: 20_000, at: date(2026, 11, 10)),
            transaction(.transfer, account: card, destination: cash, minor: 7_000, at: date(2026, 11, 12)), // 从卡转出，不算还款
            transaction(.expense, account: card, minor: 1_000, at: date(2026, 11, 15), status: .reversed), // 已冲销
        ]
        let summary = LiabilityCycleEngine.evaluate(
            accountID: card, transactions: transactions, period: period
        )
        XCTAssertEqual(summary.spendMinor, 50_000)
        XCTAssertEqual(summary.refundsMinor, 5_000)
        XCTAssertEqual(summary.paymentsMinor, 20_000)
        XCTAssertEqual(summary.netIncreaseMinor, 25_000)
        XCTAssertTrue(summary.headline.contains("本期消费"))
    }

    func testCycleSummaryEmptyIsZero() {
        let summary = LiabilityCycleEngine.evaluate(
            accountID: AccountID(), transactions: [],
            period: DateInterval(start: date(2026, 11, 1), end: date(2026, 12, 1))
        )
        XCTAssertEqual(summary.netIncreaseMinor, 0)
        XCTAssertEqual(summary.spendMinor, 0)
    }
}
