import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 24 轮 TDD：**周报的文案不能编结论**（数字已由引擎给，这里守"说的话"）。
final class WeeklyReviewHonestyTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    private func tx(_ type: TransactionType, _ minor: Int64, daysAgo: Double) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: minor, currency: cny),
                    occurredAt: now.addingTimeInterval(-daysAgo * 86_400), source: .manual)
    }

    private func review(_ transactions: [Transaction], goals: [GoalDefinition] = [],
                        recurring: [RecurringSeries] = []) -> WeeklyReview {
        WeeklyReviewEngine.weekly(
            transactions: transactions, goals: goals, recurring: recurring,
            reference: now, currency: cny, timeZone: calendar.timeZone
        )
    }

    /// 上周没有支出记录时，不能说"支出与上周基本持平"——那是编出来的比较。
    func testNoBaselineDoesNotClaimStableSpending() throws {
        let result = review([tx(.expense, 5_000, daysAgo: 1)])
        let change = try XCTUnwrap(result.sections.first { $0.title == "变化" })
        XCTAssertFalse(change.lines.contains { $0.contains("基本持平") },
                       "上周没有数据时不该说持平：\(change.lines)")
        XCTAssertTrue(change.lines.contains { $0.contains("无法比较") }, "\(change.lines)")
    }

    /// 有真实基线时仍然照常说持平/多花。
    func testRealBaselineStillCompares() throws {
        let result = review([
            tx(.expense, 5_000, daysAgo: 1),        // 本周
            tx(.expense, 5_100, daysAgo: 9),        // 上周
        ])
        let change = try XCTUnwrap(result.sections.first { $0.title == "变化" })
        XCTAssertTrue(change.lines.contains { $0.contains("基本持平") }, "\(change.lines)")
    }

    /// 只有收入的一周不算"一切正常"（发薪周是有事可说的）。
    func testIncomeOnlyWeekIsNotAllClear() {
        let result = review([tx(.income, 1_800_000, daysAgo: 2)])
        XCTAssertFalse(result.isAllClear, "只有收入也有话可说：\(result.sections.map(\.title))")
        XCTAssertTrue(result.sections.first { $0.title == "本周收支" }?.lines.first?.contains("收入") == true)
    }

    /// 完全空的一周才是"一切正常"。
    func testEmptyWeekIsAllClear() {
        XCTAssertTrue(review([]).isAllClear)
    }

    /// **已过期的固定扣费不能显示成"今天扣费"**（向零截断的经典坑）。
    func testPastDueObligationIsNotShownAsToday() {
        let series = RecurringSeries(
            merchantID: MerchantID(), kind: .subscription, medianAmountMinor: 3_000,
            currency: cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: now.addingTimeInterval(-30.5 * 86_400),
            nextExpectedAt: now.addingTimeInterval(-0.5 * 86_400)      // 半天前就该扣了
        )
        let result = review([tx(.expense, 5_000, daysAgo: 1)], recurring: [series])
        let upcoming = result.sections.first { $0.title == "下周预告" }?.lines ?? []
        XCTAssertFalse(upcoming.contains { $0.contains("今天") },
                       "已过期的东西不能说成今天扣费：\(upcoming)")
    }

    /// 还有半天到期 → 说"今天"是合理的（保守）。
    func testDueWithinADayReadsAsToday() {
        let series = RecurringSeries(
            merchantID: MerchantID(), kind: .subscription, medianAmountMinor: 3_000,
            currency: cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: now.addingTimeInterval(-29.5 * 86_400),
            nextExpectedAt: now.addingTimeInterval(0.5 * 86_400)
        )
        let result = review([tx(.expense, 5_000, daysAgo: 1)], recurring: [series])
        let upcoming = result.sections.first { $0.title == "下周预告" }?.lines ?? []
        XCTAssertTrue(upcoming.contains { $0.contains("今天") }, "\(upcoming)")
    }

    /// 逾期不到一天的"预期收入未到账"不该报（"已 0 天未到账"是废话）。
    func testSubDayOverdueIncomeIsNotReported() {
        let model = IncomeModel(
            medianAmountMinor: 1_800_000, currency: cny, medianIntervalDays: 30,
            reliability: .salary, occurrences: 6,
            nextExpectedAt: now.addingTimeInterval(-0.5 * 86_400),      // 半天前
            expectedLowMinor: 1_700_000, expectedHighMinor: 1_900_000
        )
        let events = LifeEventDetector.detect(
            transactions: [tx(.income, 1_800_000, daysAgo: 31)], income: model,
            reference: now, currency: cny, timeZone: calendar.timeZone
        )
        XCTAssertFalse(events.contains { $0.headline.contains("未到账") },
                       "逾期不到一天不该报：\(events.map { $0.headline })")
    }
}
