import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C12-B v4：提前还款模拟（省利息/缩期数，边界不吹）。
final class EarlyRepaymentTests: XCTestCase {
    func testExtraPaymentSavesInterestAndMonths() {
        let impact = EarlyRepaymentSimulator.impact(
            principalMinor: 1_000_000, aprBps: 1200, monthlyPaymentMinor: 100_000,
            extraMinor: 200_000, month: 1
        )
        XCTAssertTrue(impact.baseline.feasible)
        XCTAssertTrue(impact.accelerated.feasible)
        XCTAssertGreaterThan(impact.interestSavedMinor, 0)
        XCTAssertGreaterThan(impact.monthsSaved, 0)
        XCTAssertTrue(impact.note.contains("提前"), impact.note)
    }

    func testZeroExtraChangesNothing() {
        let impact = EarlyRepaymentSimulator.impact(
            principalMinor: 1_000_000, aprBps: 1200, monthlyPaymentMinor: 100_000,
            extraMinor: 0
        )
        XCTAssertEqual(impact.interestSavedMinor, 0)
        XCTAssertEqual(impact.monthsSaved, 0)
        XCTAssertEqual(impact.baseline, impact.accelerated)
    }

    func testExtraCappedAtRemainingBalance() {
        // 多还远大于剩余本金：不会多付，期数最多到 1
        let impact = EarlyRepaymentSimulator.impact(
            principalMinor: 50_000, aprBps: 1200, monthlyPaymentMinor: 100_000,
            extraMinor: 10_000_000, month: 1
        )
        XCTAssertTrue(impact.accelerated.feasible)
        XCTAssertEqual(impact.accelerated.installments.last?.remainingMinor, 0)
        XCTAssertEqual(impact.accelerated.totalInterestMinor, impact.accelerated.installments.reduce(0) { $0 + $1.interestMinor })
    }

    func testExtraAfterPayoffHasNoEffect() {
        let impact = EarlyRepaymentSimulator.impact(
            principalMinor: 300_000, aprBps: 0, monthlyPaymentMinor: 100_000,
            extraMinor: 50_000, month: 12
        )
        XCTAssertEqual(impact.monthsSaved, 0)
        XCTAssertEqual(impact.interestSavedMinor, 0)
    }

    func testScheduleStillFeasibleWithExtraPayment() {
        let schedule = LoanAmortization.schedule(
            principalMinor: 1_000_000, aprBps: 1200, monthlyPaymentMinor: 100_000,
            oneTimeExtraMinor: 300_000, oneTimeExtraMonth: 2
        )
        XCTAssertTrue(schedule.feasible)
        let principalPaid = schedule.installments.reduce(Int64(0)) { $0 + $1.principalMinor }
        XCTAssertEqual(principalPaid, 1_000_000, "含多还后本金总和仍必须等于本金")
    }
}
