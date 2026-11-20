import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C12-B v5：还款日提醒候选（统一注意力入口的输入）。
final class LiabilityAttentionTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d, hour: 9))!
    }
    private let account = AccountID()

    private func snapshot(due: Date?, outstanding: Int64 = 300_000, minimum: Int64 = 30_000) -> LiabilitySnapshot {
        LiabilitySnapshot(
            accountID: account, kind: .creditCard, outstandingMinor: outstanding,
            creditLimitMinor: 1_000_000, availableCreditMinor: 700_000, utilization: 0.3,
            statementPeriod: nil, paymentDueDate: due,
            minimumPaymentDueMinor: minimum, estimatedMonthlyInterestMinor: 0
        )
    }

    private func portfolio(_ snapshots: [LiabilitySnapshot]) -> LiabilityPortfolioSnapshot {
        LiabilityPortfolioSnapshot(
            liabilities: snapshots, totalOutstandingMinor: 0, totalCreditLimitMinor: nil,
            weightedAPRBps: nil, totalMinimumPaymentMinor: 0,
            totalEstimatedMonthlyInterestMinor: 0, nextDueDate: nil, headline: ""
        )
    }

    func testDueWithinWindowProducesCandidate() {
        let now = date(2026, 11, 20)
        let candidates = LiabilityAttention.dueCandidates(
            portfolio: portfolio([snapshot(due: date(2026, 11, 23))]),
            accountNames: [account: "测试卡"], now: now, calendar: calendar
        )
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates[0].source, "debtDue")
        XCTAssertEqual(candidates[0].priority, .p2, "3 天内到期为 P2")
        XCTAssertTrue(candidates[0].detail.contains("最低还款"))
        XCTAssertTrue(candidates[0].detail.contains("3 天后"))
        XCTAssertTrue(candidates[0].episodeKey.hasPrefix("debt-due:"))
    }

    func testOverdueIsP1() {
        let now = date(2026, 11, 20)
        let candidates = LiabilityAttention.dueCandidates(
            portfolio: portfolio([snapshot(due: date(2026, 11, 18))]),
            accountNames: [account: "测试卡"], now: now, calendar: calendar
        )
        XCTAssertEqual(candidates.first?.priority, .p1)
        XCTAssertTrue(candidates.first?.detail.contains("逾期") ?? false)
    }

    func testFarFutureDueIsIgnored() {
        let now = date(2026, 11, 20)
        let candidates = LiabilityAttention.dueCandidates(
            portfolio: portfolio([snapshot(due: date(2027, 1, 5))]),
            accountNames: [account: "测试卡"], now: now, calendar: calendar
        )
        XCTAssertTrue(candidates.isEmpty)
    }

    func testSettledAccountIsIgnored() {
        let now = date(2026, 11, 20)
        let candidates = LiabilityAttention.dueCandidates(
            portfolio: portfolio([snapshot(due: date(2026, 11, 23), outstanding: 0, minimum: 0)]),
            accountNames: [account: "测试卡"], now: now, calendar: calendar
        )
        XCTAssertTrue(candidates.isEmpty, "已还清的卡不提醒")
    }

    func testReminderPlanFiresDayBeforeAt9() {
        let now = date(2026, 11, 20)
        let plan = LiabilityAttention.reminderPlan(
            portfolio: portfolio([snapshot(due: date(2026, 11, 23))]),
            accountNames: [account: "测试卡"], now: now, calendar: calendar
        )
        XCTAssertEqual(plan.count, 1)
        XCTAssertTrue(plan[0].identifier.hasPrefix("yuzhang.debt-due."))
        let components = calendar.dateComponents([.month, .day, .hour], from: plan[0].fireDate)
        XCTAssertEqual(components.month, 11)
        XCTAssertEqual(components.day, 22, "到期前一天")
        XCTAssertEqual(components.hour, 9)
        XCTAssertTrue(plan[0].body.contains("最低还款"))
    }

    func testReminderPlanSkipsFarFuture() {
        let now = date(2026, 11, 20)
        let plan = LiabilityAttention.reminderPlan(
            portfolio: portfolio([snapshot(due: date(2026, 12, 5))]),
            accountNames: [:], now: now, calendar: calendar
        )
        XCTAssertTrue(plan.isEmpty)
    }

    func testReminderPlanSkipsWhySettled() {
        let now = date(2026, 11, 20)
        let plan = LiabilityAttention.reminderPlan(
            portfolio: portfolio([snapshot(due: date(2026, 11, 22), outstanding: 0, minimum: 0)]),
            accountNames: [:], now: now, calendar: calendar
        )
        XCTAssertTrue(plan.isEmpty)
    }

    func testSameAccountAndDueDateHasStableEpisodeKey() {
        let now = date(2026, 11, 20)
        let input = portfolio([snapshot(due: date(2026, 11, 23))])
        let first = LiabilityAttention.dueCandidates(
            portfolio: input, accountNames: [:], now: now, calendar: calendar
        )
        let second = LiabilityAttention.dueCandidates(
            portfolio: input, accountNames: [:], now: now, calendar: calendar
        )
        XCTAssertEqual(first.first?.episodeKey, second.first?.episodeKey, "同一天同一卡只该有一条")
    }
}
