import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangData

/// 重复记账的存储层：迁移、往返、幂等。
///
/// 幂等是这里唯一真正危险的地方——`recurring_occurrences.period_key` 是主键，
/// 靠数据库约束兜住"同一期被记两次"，而不是只靠上层逻辑自觉。
final class RecurringPlanStoreTests: XCTestCase {
    private var store: LedgerStore!
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()

    override func setUpWithError() throws {
        store = try LedgerStore(inMemory: true)
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, hour: Int = 9) -> Date {
        var components = DateComponents()
        components.year = year; components.month = month; components.day = day
        components.hour = hour
        return calendar.date(from: components)!
    }

    private func plan(id: String = "p1", day: Int = 15, next: Date) -> RecurringPlan {
        RecurringPlan(
            id: RecurringPlanID(rawValue: id), name: "房贷还款", amountMinor: 482_300,
            currency: .cny, cadence: .monthly(day: day), nextDueAt: next, createdAt: date(2026, 1, 1)
        )
    }

    func testMigrationReachesLatestVersion() async throws {
        XCTAssertGreaterThanOrEqual(Migrations.latestVersion, 10)
        // 迁移跑完后表必须存在且可查（建表失败这里会直接抛错）
        let plans = try await store.fetchRecurringPlans()
        XCTAssertTrue(plans.isEmpty)
    }

    func testRoundTripPreservesCadenceAndFields() async throws {
        var original = plan(next: date(2026, 8, 15))
        original.note = "每月 15 号"
        try await store.upsertRecurringPlan(original)

        let loaded = try await store.fetchRecurringPlans()
        XCTAssertEqual(loaded.count, 1)
        XCTAssertEqual(loaded[0].name, "房贷还款")
        XCTAssertEqual(loaded[0].amountMinor, 482_300)
        XCTAssertEqual(loaded[0].cadence, .monthly(day: 15))
        XCTAssertEqual(calendar.component(.day, from: loaded[0].nextDueAt), 15)
        XCTAssertEqual(loaded[0].note, "每月 15 号")
        XCTAssertFalse(loaded[0].isPaused)
    }

    func testRoundTripCoversAllCadences() async throws {
        let cases: [RecurrenceCadence] = [
            .daily(every: 3), .weekly(weekday: 4), .monthly(day: 31),
            .quarterly(day: 10), .yearly(month: 3, day: 1),
        ]
        for (index, cadence) in cases.enumerated() {
            try await store.upsertRecurringPlan(RecurringPlan(
                id: RecurringPlanID(rawValue: "c\(index)"), name: "计划\(index)", amountMinor: 1_000,
                currency: .cny, cadence: cadence, nextDueAt: date(2026, 8, 15), createdAt: date(2026, 1, 1)
            ))
        }
        let loaded = try await store.fetchRecurringPlans()
        XCTAssertEqual(Set(loaded.map(\.cadence)), Set(cases), "每种节奏都要能原样存回来")
    }

    func testPauseAndDelete() async throws {
        let target = plan(next: date(2026, 8, 15))
        try await store.upsertRecurringPlan(target)
        try await store.setRecurringPlanPaused(id: target.id, paused: true)
        var loaded = try await store.fetchRecurringPlans()
        XCTAssertTrue(loaded[0].isPaused)

        try await store.setRecurringPlanPaused(id: target.id, paused: false)
        loaded = try await store.fetchRecurringPlans()
        XCTAssertFalse(loaded[0].isPaused)

        try await store.deleteRecurringPlan(id: target.id)
        loaded = try await store.fetchRecurringPlans()
        XCTAssertTrue(loaded.isEmpty)
    }

    /// 幂等的核心：同一期重复写入只留一条，且计划只推进一次。
    func testOccurrenceIsIdempotent() async throws {
        let target = plan(next: date(2026, 8, 15))
        try await store.upsertRecurringPlan(target)
        let occurrence = RecurringOccurrence(
            planID: target.id, name: target.name, amountMinor: target.amountMinor, currency: .cny,
            categoryID: nil, accountID: nil, dueDate: date(2026, 8, 15),
            periodKey: RecurringPlanEngine.periodKey(planID: target.id, dueDate: date(2026, 8, 15), calendar: calendar),
            nextDueAfter: date(2026, 9, 15)
        )
        try await store.recordRecurringOccurrence(occurrence, planNextDueAt: date(2026, 9, 15), generatedCount: 1)
        // 再写一次同一期（模拟进程重启后重算）
        try await store.recordRecurringOccurrence(occurrence, planNextDueAt: date(2026, 10, 15), generatedCount: 2)

        let keys = try await store.generatedPeriodKeys()
        XCTAssertEqual(keys.count, 1, "同一期只允许存在一条记录")
        let loaded = try await store.fetchRecurringPlans()
        XCTAssertEqual(calendar.component(.month, from: loaded[0].nextDueAt), 10, "计划推进以最后一次为准（内容不重复）")
    }

    /// 完整闭环：引擎算出到期 → 写库 → 再算一次不应该重复产出。
    func testEndToEndMaterializationIsNotRepeated() async throws {
        let target = plan(next: date(2026, 5, 15))
        try await store.upsertRecurringPlan(target)

        func runOnce() async throws -> [RecurringOccurrence] {
            let plans = try await store.fetchRecurringPlans()
            let existing = try await store.generatedPeriodKeys()
            let materialization = RecurringPlanEngine.materialize(
                plans: plans, now: date(2026, 8, 3), existingPeriodKeys: existing, calendar: calendar,
                periodKeyFor: { RecurringPlanEngine.periodKey(planID: $0, dueDate: $1, calendar: self.calendar) }
            )
            // 与 App 一致：**逐期**落库（用每期自带的 nextDueAfter），不是只在最后推进一次
            for occurrence in materialization.occurrences {
                let final = materialization.updatedPlans.first { $0.id == occurrence.planID }
                try await store.recordRecurringOccurrence(
                    occurrence,
                    planNextDueAt: occurrence.nextDueAfter,
                    generatedCount: final?.generatedCount ?? 1
                )
            }
            return materialization.occurrences
        }

        let first = try await runOnce()
        XCTAssertEqual(first.count, 3, "5/15、6/15、7/15 三期")

        let second = try await runOnce()
        XCTAssertTrue(second.isEmpty, "第二次运行不能再产出任何期次（否则就是重复记账）")

        let allKeys = try await store.generatedPeriodKeys()
        XCTAssertEqual(allKeys.count, 3, "三期都要留下记录，不能只留最后一期")
        let loaded = try await store.fetchRecurringPlans()
        XCTAssertEqual(calendar.component(.month, from: loaded[0].nextDueAt), 8, "8/15 是下一期")
        XCTAssertEqual(loaded[0].generatedCount, 3)
    }
}
