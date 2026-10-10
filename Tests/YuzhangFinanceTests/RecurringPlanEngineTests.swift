import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 重复记账引擎：自然语言识别 + 日期推进 + 到期生成。
///
/// 这三块各有典型陷阱：
///   - 识别：中文数字、"每个"与"每"混用、"订阅"这类只可推测的线索；
///   - 日期：月末夹取（31 号在 2 月 → 28 号），且**下个月必须回到 31**；
///   - 生成：幂等（同一期不能生成两次）、长期未打开时的补记上限、暂停的计划不算数。
final class RecurringPlanEngineTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 9) -> Date {
        var components = DateComponents()
        components.year = year; components.month = month; components.day = day
        components.hour = hour; components.minute = 30
        return calendar.date(from: components)!
    }

    // MARK: - 识别

    func testDetectsMonthlyFromUserPhrase() {
        let detected = RecurringPlanEngine.detectRecurrence(
            in: "房贷还款 4823 每个月15号都还", reference: date(2026, 8, 3), calendar: calendar
        )
        XCTAssertEqual(detected?.cadence, .monthly(day: 15))
        XCTAssertEqual(detected?.isExplicit, true, "文本里写了「每个月15号」，属于明确表达")
    }

    func testDetectsMonthlyVariants() {
        let cases: [(String, RecurrenceCadence)] = [
            ("每月 1 号房租 3000", .monthly(day: 1)),
            ("每月十五号交房租", .monthly(day: 15)),
            ("每月20日还款 5000", .monthly(day: 20)),
            ("每个月都要还 3000（没说具体哪一天）", .monthly(day: 3)),   // 没说日子 → 用今天，界面会标注可改
            ("每年3月1日交保险 2400", .yearly(month: 3, day: 1)),
            ("每季度交物业费 1200", .quarterly(day: 3)),
        ]
        for (text, expected) in cases {
            let detected = RecurringPlanEngine.detectRecurrence(in: text, reference: date(2026, 8, 3), calendar: calendar)
            XCTAssertEqual(detected?.cadence, expected, "文本：\(text)")
            XCTAssertEqual(detected?.isExplicit, true, "文本：\(text)")
        }
    }

    func testDetectsWeeklyWithWeekday() {
        // 「每周三」→ 日历里周三 = weekday 4（周日=1）
        let detected = RecurringPlanEngine.detectRecurrence(
            in: "每周三买咖啡 28", reference: date(2026, 8, 3), calendar: calendar
        )
        XCTAssertEqual(detected?.cadence, .weekly(weekday: 4))
    }

    func testSubscriptionCueIsMarkedAsGuessNotExplicit() {
        let detected = RecurringPlanEngine.detectRecurrence(
            in: "iCloud 订阅 6 元", reference: date(2026, 8, 3), calendar: calendar
        )
        XCTAssertEqual(detected?.cadence, .monthly(day: 3))
        XCTAssertEqual(detected?.isExplicit, false, "只凭「订阅」是推测，界面必须标注出来让用户改")
    }

    func testPlainExpenseHasNoRecurrence() {
        XCTAssertNil(RecurringPlanEngine.detectRecurrence(
            in: "咖啡 35", reference: date(2026, 8, 3), calendar: calendar
        ))
    }

    // MARK: - 日期推进（月末夹取）

    func testMonthlyClampsToMonthEndAndComesBack() {
        // 2026 不是闰年：1/31 → 2/28
        let february = RecurringPlanEngine.nextDue(after: date(2026, 1, 31), cadence: .monthly(day: 31), calendar: calendar)
        XCTAssertEqual(calendar.dateComponents([.year, .month, .day], from: february).day, 28)
        // 关键：再下一个月必须回到 31，而不是停在 28
        let march = RecurringPlanEngine.nextDue(after: february, cadence: .monthly(day: 31), calendar: calendar)
        let marchComponents = calendar.dateComponents([.year, .month, .day], from: march)
        XCTAssertEqual(marchComponents.month, 3)
        XCTAssertEqual(marchComponents.day, 31, "夹取必须每次从 cadence 的原始 day 重算，否则会永久停在 28")
    }

    func testMonthlyClampsInLeapYear() {
        let february = RecurringPlanEngine.nextDue(after: date(2024, 1, 31), cadence: .monthly(day: 31), calendar: calendar)
        let components = calendar.dateComponents([.year, .month, .day], from: february)
        XCTAssertEqual(components.month, 2)
        XCTAssertEqual(components.day, 29, "2024 是闰年 → 2/29")
    }

    func testYearlyOnLeapDayFallsBackToFeb28() {
        let next = RecurringPlanEngine.nextDue(after: date(2024, 2, 29), cadence: .yearly(month: 2, day: 29), calendar: calendar)
        let components = calendar.dateComponents([.year, .month, .day], from: next)
        XCTAssertEqual(components.year, 2025)
        XCTAssertEqual(components.month, 2)
        XCTAssertEqual(components.day, 28)
    }

    func testFirstDueUsesThisMonthWhenStillAhead() {
        let due = RecurringPlanEngine.firstDue(cadence: .monthly(day: 15), from: date(2026, 8, 3), calendar: calendar)
        XCTAssertEqual(calendar.component(.day, from: due), 15)
        XCTAssertEqual(calendar.component(.month, from: due), 8)
    }

    func testFirstDueRollsToNextMonthWhenDayPassed() {
        let due = RecurringPlanEngine.firstDue(cadence: .monthly(day: 15), from: date(2026, 8, 20), calendar: calendar)
        XCTAssertEqual(calendar.component(.month, from: due), 9)
        XCTAssertEqual(calendar.component(.day, from: due), 15)
    }

    // MARK: - 到期生成

    private func plan(day: Int, next: Date, amount: Int64 = 482_300, paused: Bool = false) -> RecurringPlan {
        RecurringPlan(
            name: "房贷还款", amountMinor: amount, currency: .cny,
            cadence: .monthly(day: day), nextDueAt: next, isPaused: paused, createdAt: date(2026, 1, 1)
        )
    }

    func testMaterializesEveryMissedPeriod() {
        // 5 月 15 日起应记，今天是 8 月 3 日 → 5/15、6/15、7/15 三期到期（8/15 还没到）
        let materialization = RecurringPlanEngine.materialize(
            plans: [plan(day: 15, next: date(2026, 5, 15))],
            now: date(2026, 8, 3),
            existingPeriodKeys: [],
            calendar: calendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.calendar) }
        )
        XCTAssertEqual(materialization.occurrences.count, 3)
        let days = materialization.occurrences.map { calendar.component(.day, from: $0.dueDate) }
        XCTAssertEqual(days, [15, 15, 15])
        let months = materialization.occurrences.map { calendar.component(.month, from: $0.dueDate) }
        XCTAssertEqual(months, [5, 6, 7])
        // 每一期都带"这一期之后的下次日期"，否则调用方无法逐期落库（审计会缺期）
        XCTAssertEqual(materialization.occurrences.map { calendar.component(.month, from: $0.nextDueAfter) }, [6, 7, 8])
        // 下一期推进到 8/15
        XCTAssertEqual(calendar.component(.month, from: materialization.updatedPlans[0].nextDueAt), 8)
        XCTAssertEqual(materialization.updatedPlans[0].generatedCount, 3)
    }

    func testMaterializationIsIdempotent() {
        let existing = [
            RecurringPlanEngine.periodKey(planID: RecurringPlanID(rawValue: "p1"), dueDate: date(2026, 6, 15), calendar: calendar),
        ]
        var target = plan(day: 15, next: date(2026, 6, 15))
        target = RecurringPlan(
            id: RecurringPlanID(rawValue: "p1"), name: target.name, amountMinor: target.amountMinor,
            currency: target.currency, cadence: target.cadence, nextDueAt: target.nextDueAt, createdAt: target.createdAt
        )
        let materialization = RecurringPlanEngine.materialize(
            plans: [target], now: date(2026, 8, 3), existingPeriodKeys: Set(existing),
            calendar: calendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.calendar) }
        )
        // 6/15 已生成过 → 只剩 7/15 一期
        XCTAssertEqual(materialization.occurrences.count, 1)
        XCTAssertEqual(calendar.component(.month, from: materialization.occurrences[0].dueDate), 7)
    }

    func testMaterializationCapsLongAbsence() {
        // 一年半没打开：不能一次冒出 18 笔，最多补 6 期，剩下的留到下次
        let materialization = RecurringPlanEngine.materialize(
            plans: [plan(day: 15, next: date(2025, 1, 15))],
            now: date(2026, 8, 3), existingPeriodKeys: [], maxPerPlan: 6,
            calendar: calendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.calendar) }
        )
        XCTAssertEqual(materialization.occurrences.count, 6)
        XCTAssertEqual(materialization.occurrences.first.map { calendar.component(.month, from: $0.dueDate) }, 1)
    }

    func testPausedPlanProducesNothing() {
        let materialization = RecurringPlanEngine.materialize(
            plans: [plan(day: 15, next: date(2026, 5, 15), paused: true)],
            now: date(2026, 8, 3), existingPeriodKeys: [], calendar: calendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.calendar) }
        )
        XCTAssertTrue(materialization.occurrences.isEmpty, "暂停的计划不该生成任何草稿")
    }

    func testNotYetDueProducesNothing() {
        let materialization = RecurringPlanEngine.materialize(
            plans: [plan(day: 15, next: date(2026, 9, 15))],
            now: date(2026, 8, 3), existingPeriodKeys: [], calendar: calendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.calendar) }
        )
        XCTAssertTrue(materialization.occurrences.isEmpty)
        XCTAssertEqual(calendar.component(.month, from: materialization.updatedPlans[0].nextDueAt), 9)
    }

    /// 幂等键按**本地日历**取年月日：同一天不同时刻必须给出同一个键，
    /// 否则"晚上打开 App"会把白天已经生成的那一期再生成一次。
    func testPeriodKeyIsStableWithinTheSameLocalDay() {
        let planID = RecurringPlanID(rawValue: "p1")
        let morning = RecurringPlanEngine.periodKey(planID: planID, dueDate: date(2026, 8, 15, hour: 0), calendar: calendar)
        let evening = RecurringPlanEngine.periodKey(planID: planID, dueDate: date(2026, 8, 15, hour: 23), calendar: calendar)
        XCTAssertEqual(morning, evening)
        let nextDay = RecurringPlanEngine.periodKey(planID: planID, dueDate: date(2026, 8, 16, hour: 0), calendar: calendar)
        XCTAssertNotEqual(morning, nextDay)
    }

    func testCadenceSummaryIsReadable() {
        XCTAssertEqual(RecurrenceCadence.monthly(day: 15).summary, "每月 15 号")
        XCTAssertEqual(RecurrenceCadence.weekly(weekday: 4).summary, "每周三")
        XCTAssertEqual(RecurrenceCadence.daily(every: 1).summary, "每天")
    }
}

// MARK: - 当期判定（这笔交易算哪一期）

extension RecurringPlanEngineTests {
    private func day(_ date: Date) -> Int { calendar.component(.day, from: date) }
    private func month(_ date: Date) -> Int { calendar.component(.month, from: date) }

    /// 提前几天交：10 号记账、账期 15 号 → 算本月这一期（否则本期会被跳过）
    func testClosestPeriodForEarlyPayment() {
        let period = RecurringPlanEngine.closestPeriod(cadence: .monthly(day: 15), near: date(2026, 10, 10), calendar: calendar)
        XCTAssertEqual(month(period), 10)
        XCTAssertEqual(day(period), 15)
    }

    /// 拖几天才记：20 号记账、账期 15 号 → 同样算本月这一期
    func testClosestPeriodForLateRecord() {
        let period = RecurringPlanEngine.closestPeriod(cadence: .monthly(day: 15), near: date(2026, 10, 20), calendar: calendar)
        XCTAssertEqual(month(period), 10)
        XCTAssertEqual(day(period), 15)
    }

    func testClosestPeriodWhenOnTime() {
        let period = RecurringPlanEngine.closestPeriod(cadence: .monthly(day: 15), near: date(2026, 10, 15), calendar: calendar)
        XCTAssertEqual(day(period), 15)
        XCTAssertEqual(month(period), 10)
    }

    /// 月末账期：2 月只有 28 天，账期 31 号要夹到 28
    func testClosestPeriodClampsMonthEnd() {
        let period = RecurringPlanEngine.closestPeriod(cadence: .monthly(day: 31), near: date(2026, 2, 28), calendar: calendar)
        XCTAssertEqual(month(period), 2)
        XCTAssertEqual(day(period), 28)
    }

    /// 跨年：1 月 1 号的账期，在 12 月底记账 → 算次年 1 月那一期
    func testClosestPeriodAcrossYearBoundary() {
        let period = RecurringPlanEngine.closestPeriod(cadence: .monthly(day: 1), near: date(2026, 12, 30), calendar: calendar)
        XCTAssertEqual(calendar.component(.year, from: period), 2027)
        XCTAssertEqual(month(period), 1)
        XCTAssertEqual(day(period), 1)
    }

    func testClosestPeriodForYearly() {
        let period = RecurringPlanEngine.closestPeriod(cadence: .yearly(month: 3, day: 1), near: date(2026, 2, 20), calendar: calendar)
        XCTAssertEqual(calendar.component(.year, from: period), 2026)
        XCTAssertEqual(month(period), 3)
        XCTAssertEqual(day(period), 1)
    }

    func testClosestPeriodForWeekly() {
        // 周三 = weekday 4；2026-08-03 是周一 → 最近的是 8/5（周三）
        let period = RecurringPlanEngine.closestPeriod(cadence: .weekly(weekday: 4), near: date(2026, 8, 3), calendar: calendar)
        XCTAssertEqual(day(period), 5)
    }

    /// 完整闭环：从"当月记账"建立计划后，引擎不应再把本期重复补出来。
    func testPlanCreatedFromCurrentPeriodDoesNotRegenerateIt() {
        let anchor = date(2026, 10, 10)                       // 提前 5 天交
        let currentPeriod = RecurringPlanEngine.closestPeriod(cadence: .monthly(day: 15), near: anchor, calendar: calendar)
        let nextDue = RecurringPlanEngine.nextDue(after: currentPeriod, cadence: .monthly(day: 15), calendar: calendar)
        XCTAssertEqual(month(nextDue), 11, "下期是 11/15")

        // 本期已作为"已生成"写入（App 会这么做）后再跑一次生成：只应产出 10/15 之后到期的期次
        let plan = RecurringPlan(
            name: "房贷还款", amountMinor: 482_300, currency: .cny,
            cadence: .monthly(day: 15), nextDueAt: nextDue, createdAt: date(2026, 10, 10)
        )
        let materialization = RecurringPlanEngine.materialize(
            plans: [plan], now: date(2026, 10, 20), existingPeriodKeys: [], calendar: calendar,
            periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.calendar) }
        )
        XCTAssertTrue(materialization.occurrences.isEmpty, "11/15 还没到，本期（10/15）已记录，不该再产出任何期次")
    }
}
