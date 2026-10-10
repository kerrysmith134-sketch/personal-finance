import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 预算与目标压力测试：边界比正常路径重要得多。
///
/// 这两个功能都涉及"跨时间推算"（月进度、距截止还有几个月），
/// 边界（月初/月末、当天到期、已过期、目标已达成、除零）最容易出问题，
/// 而出问题时用户看到的是**荒谬的数字**（比如"这个月还要存 12 万"）。
final class BudgetAndGoalStressTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()
    private let cny = CurrencyCode.cny

    private func date(_ year: Int, _ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!
    }

    private let diningID = CategoryID()
    private var categories: [CategoryRecord] {
        [CategoryRecord(id: diningID, name: "餐饮", isDefault: false, kind: .expense)]
    }

    private func expense(_ minor: Int64, _ date: Date) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: cny), occurredAt: date,
            categoryID: diningID, source: .manual
        )
    }

    // MARK: - 预算

    private func status(spent: Int64, limit: Int64, on day: Int) -> CategoryBudgetStatus? {
        let reference = date(2026, 10, day)
        let transactions = spent > 0 ? [expense(spent, reference)] : []
        return BudgetEngine.statuses(
            transactions: transactions, categories: categories,
            budgets: [CategoryBudget(categoryID: diningID, monthlyMinor: limit)],
            reference: reference, currency: cny, calendar: calendar
        ).first
    }

    /// 月中花掉 50%（月内进度 48%）属于正常——判定要看月内进度，否则会误报制造焦虑。
    func testMidMonthSpendingWithinToleranceIsOnTrack() throws {
        // 10 月 15 日：月内进度 ≈48%，花 50% 在 10pt 容差内
        let result = try XCTUnwrap(status(spent: 50_000, limit: 100_000, on: 15))
        XCTAssertEqual(result.pace, .onTrack, "月中花 50% 不该被标成偏快（实际 \(result.pace.rawValue)）")
    }

    /// 明显超前于月内进度时提示 watch（引擎设计：超出进度 10pt 以上）。
    func testFastPaceIsFlagged() throws {
        // 10 月 5 日：进度约 16%，却花掉 60% → 明显偏快
        let result = try XCTUnwrap(status(spent: 60_000, limit: 100_000, on: 5))
        XCTAssertEqual(result.pace, .watch, "月初就花掉 60% 应提示偏快（实际 \(result.pace.rawValue)）")
    }

    /// 超预算 → over，且超出额算得对。
    func testOverBudget() throws {
        let result = try XCTUnwrap(status(spent: 120_000, limit: 100_000, on: 20))
        XCTAssertEqual(result.pace, .over)
        XCTAssertEqual(result.overMinor, 20_000)
        XCTAssertEqual(result.remainingMinor, 0, "超预算时剩余应为 0，不能是负数")
        XCTAssertFalse(result.remainingMinor < 0)
    }

    /// 没花钱时不该报"还有多少可用"以外的怪结论。
    func testZeroSpending() throws {
        let result = try XCTUnwrap(status(spent: 0, limit: 100_000, on: 1))
        XCTAssertEqual(result.spentMinor, 0)
        XCTAssertEqual(result.remainingMinor, 100_000)
        XCTAssertEqual(result.usagePercent, 0)
    }

    /// 限额 0 视为"没设预算"，不参与统计（否则会算出 Inf/NaN 显示成乱码）。
    func testZeroLimitIsTreatedAsNoBudget() {
        XCTAssertNil(status(spent: 5_000, limit: 0, on: 10), "限额 0 = 未设预算，应直接不参与")
    }

    /// 月末最后一天：进度接近 100%，此时"花满预算"应算正常而不是超标。
    func testLastDayOfMonthFullSpendIsOnTrack() throws {
        // 10 月 31 日（月内进度 100%），花掉 95% 应正常
        let result = try XCTUnwrap(status(spent: 95_000, limit: 100_000, on: 31))
        XCTAssertEqual(result.pace, .onTrack, "月末花掉 95% 是正常的（实际 \(result.pace.rawValue)）")
    }

    // MARK: - 目标

    private func goal(target: Int64, deadline: Date?) -> GoalDefinition {
        GoalDefinition(
            name: "旅行基金", targetMinor: target, currency: cny,
            deadline: deadline, createdAt: date(2026, 1, 1)
        )
    }

    /// 有截止日 → 算出"每月还要存多少"。
    func testRequiredMonthlyWithDeadline() throws {
        // 目标 12 万，10/1 创建、12/31 前完成 → 3 个月 → 每月 4 万
        let progress = GoalEngine.progress(
            goal: goal(target: 1_200_000, deadline: date(2026, 12, 31)),
            transactions: [], reference: date(2026, 10, 1)
        )
        XCTAssertEqual(progress.savedMinor, 0)
        // 按剩余**天数**折算（10/1→12/31 是 91 天 ≈ 2.99 个月），不是按整月数
        let monthly = try XCTUnwrap(progress.requiredMonthlyMinor)
        XCTAssertEqual(Double(monthly), 400_000, accuracy: 20_000, "应在 40 万附近，实际 \(monthly)")
    }

    /// 没有截止日：不能瞎算"每月要存多少"（那是在制造假精确）。
    func testNoDeadlineMeansNoRequiredMonthly() {
        let progress = GoalEngine.progress(
            goal: goal(target: 1_200_000, deadline: nil),
            transactions: [], reference: date(2026, 10, 1)
        )
        XCTAssertNil(progress.requiredMonthlyMinor, "没有截止日就不该给出月供（禁假精确）")
    }

    /// 没有存款时进度为 0，剩余等于目标（不能出现负数或 NaN）。
    func testProgressWithoutSavings() {
        let progress = GoalEngine.progress(
            goal: goal(target: 50_000, deadline: date(2026, 12, 31)),
            transactions: [], reference: date(2026, 10, 1)
        )
        XCTAssertEqual(progress.percent, 0, "没有存款时进度是 0")
        XCTAssertEqual(progress.remainingMinor, 50_000)
        XCTAssertEqual(progress.savedMinor, 0)
    }

    /// 截止日已过：不能出现负数个月（会算出"每月倒着存"）。
    func testExpiredDeadlineDoesNotProduceNegativeMonths() {
        let progress = GoalEngine.progress(
            goal: goal(target: 1_200_000, deadline: date(2026, 8, 1)),
            transactions: [], reference: date(2026, 10, 1)
        )
        if let monthly = progress.requiredMonthlyMinor {
            XCTAssertGreaterThan(monthly, 0, "已过期时应要求尽快存完，而不是负数或 0")
        }
        XCTAssertTrue(progress.percent.isFinite)
    }

    /// 目标金额为 0 不能除零。
    func testZeroTargetDoesNotDivideByZero() {
        let progress = GoalEngine.progress(
            goal: goal(target: 0, deadline: nil),
            transactions: [], reference: date(2026, 10, 1)
        )
        XCTAssertTrue(progress.percent.isFinite, "目标为 0 时进度不能是 NaN")
    }

    /// 时钟回拨（截止日在创建之前）不能让 DateInterval 崩（历史 TDD 战役踩过 trap）。
    func testClockRollbackDoesNotTrap() {
        let progress = GoalEngine.progress(
            goal: goal(target: 100_000, deadline: date(2026, 1, 1)),
            transactions: [], reference: date(2026, 1, 1)
        )
        XCTAssertTrue(progress.percent.isFinite)
        XCTAssertGreaterThanOrEqual(progress.remainingMinor, 0)
    }
}
