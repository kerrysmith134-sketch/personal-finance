import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 16 轮 TDD：**目标进度/节奏的边界语料**。
///
/// 关注"界面会不会说出荒唐的话"：截止日已过时还报"每月需存 X"、
/// 目标刚建 1 小时就按 30 倍外推、目标已达成还提示要存钱。
final class GoalProjectionCorpusTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    private func goal(target: Int64, createdAt: Date, deadline: Date?) -> GoalDefinition {
        GoalDefinition(name: "旅行基金", targetMinor: target, currency: cny, deadline: deadline, createdAt: createdAt)
    }

    private func income(_ minor: Int64, at date: Date) -> Transaction {
        Transaction(accountID: AccountID(), type: .income,
                    amount: Money(unchecked: minor, currency: cny), occurredAt: date, source: .manual)
    }

    /// **截止日已过**：不能再报"每月需存 X"（那会算出一个 3 倍于剩余的荒唐数），
    /// 状态要明确表示"已过期"。
    func testPastDeadlineDoesNotInventAMonthlyRequirement() {
        let past = now.addingTimeInterval(-30 * 86_400)
        let progress = GoalEngine.progress(
            goal: goal(target: 3_000_000, createdAt: now.addingTimeInterval(-120 * 86_400), deadline: past),
            transactions: [income(500_000, at: now.addingTimeInterval(-100 * 86_400))], reference: now
        )
        if let monthly = progress.requiredMonthlyMinor {
            XCTAssertLessThanOrEqual(monthly, progress.remainingMinor * 2,
                                     "截止日已过，「每月需存」不该比剩余还大得多：\(monthly)")
        }
        XCTAssertEqual(progress.status, .overdue,
                       "截止日已过要说「已过期」，不能还按「在轨/有风险」来解释")
    }

    /// 目标刚建不到一天：**不能**按 30 倍外推月节奏（界面会显示"每月可存 ¥30 万"这种鬼话）。
    /// 与"日均消费"那次的修法同源：观察窗口不足一天，就不该给月化结论。
    func testFreshGoalDoesNotExtrapolateMonthlyPace() {
        let created = now.addingTimeInterval(-3_600)      // 1 小时前
        let progress = GoalEngine.progress(
            goal: goal(target: 5_000_000, createdAt: created, deadline: nil),
            transactions: [income(1_000_000, at: now.addingTimeInterval(-1_800))], reference: now
        )
        if let projected = progress.projectedNetPaceMonthlyMinor, projected > 0 {
            XCTAssertLessThanOrEqual(projected, 1_000_000 * 2,
                                     "1 小时的收入不该外推成 30 天的月节奏：\(projected)")
        }
        XCTAssertEqual(progress.status, .insufficientData, "冷启动不下结论")
    }

    /// 已达成：剩余为 0、进度 100%，且不该再提示"每月需存"。
    func testAchievedGoalHasNoMonthlyRequirement() {
        let progress = GoalEngine.progress(
            goal: goal(target: 100_000, createdAt: now.addingTimeInterval(-60 * 86_400),
                       deadline: now.addingTimeInterval(60 * 86_400)),
            transactions: [income(200_000, at: now.addingTimeInterval(-30 * 86_400))], reference: now
        )
        XCTAssertEqual(progress.status, .achieved)
        XCTAssertEqual(progress.remainingMinor, 0)
        XCTAssertEqual(progress.percent, 100, accuracy: 0.001)
        XCTAssertTrue(progress.requiredMonthlyMinor == nil || progress.requiredMonthlyMinor == 0,
                      "已达成就不该再要求每月存钱")
    }

    /// 目标为 0：不能出 NaN/inf（会被渲染成 "nan%"）。
    func testZeroTargetDoesNotProduceNaN() {
        let progress = GoalEngine.progress(
            goal: goal(target: 0, createdAt: now.addingTimeInterval(-30 * 86_400), deadline: nil),
            transactions: [], reference: now
        )
        XCTAssertFalse(progress.percent.isNaN)
        XCTAssertFalse(progress.percent.isInfinite)
    }

    /// 时钟回拨/未来创建时间：不崩（历史 R10 记录过 DateInterval trap）。
    func testFutureCreatedAtDoesNotTrap() {
        let progress = GoalEngine.progress(
            goal: goal(target: 100_000, createdAt: now.addingTimeInterval(86_400), deadline: nil),
            transactions: [], reference: now
        )
        XCTAssertEqual(progress.savedMinor, 0)
        XCTAssertFalse(progress.percent.isNaN)
    }

    /// 只有支出（净流为负）时，"已存"不能是负数（否则进度条会往回走）。
    func testNegativeNetFlowDoesNotMakeSavedNegative() {
        let expense = Transaction(accountID: AccountID(), type: .expense,
                                  amount: Money(unchecked: 50_000, currency: cny),
                                  occurredAt: now.addingTimeInterval(-10 * 86_400), source: .manual)
        let progress = GoalEngine.progress(
            goal: goal(target: 1_000_000, createdAt: now.addingTimeInterval(-30 * 86_400), deadline: nil),
            transactions: [expense], reference: now
        )
        XCTAssertGreaterThanOrEqual(progress.savedMinor, 0)
        XCTAssertGreaterThanOrEqual(progress.percent, 0)
    }
}
