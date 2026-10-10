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
        XCTAssertGreaterThanOrEqual(Migrations.latestVersion, 11)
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


// MARK: - 迁移 011 的表重建（真实风险点：transactions 被 transaction_operations 外键引用）

extension RecurringPlanStoreTests {
    /// 011 要重建 `transactions`（去掉写死枚举的 source CHECK）。
    /// 但 `transaction_operations.transaction_id` 外键指向它，且有子行——
    /// 在**外键开启**的情况下 `DROP TABLE transactions` 会失败（SQLite 官方 12 步流程
    /// 的第一步就是关掉外键）。这条用例专门锁住"老库带着数据升级"这个真实场景。
    func testMigration011RebuildsTransactionsWithChildRows() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-mig011-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: path) }

        // 1) 先建到一个"旧版本"的库：直接用最新版建库后手工降版本会缺列，所以这里
        //    走真实路径——第一次打开即完成全部迁移。
        let store = try LedgerStore(path: path.path)
        let account = try await store.ensureAccount(name: "现金", type: .cash, currency: .cny)
        let transaction = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("mig011"),
            type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny),
            accountID: account.id,
            occurredAt: Date(),
            source: .manual
        ))
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("mig011-child"),
            type: .expense, amount: Money(unchecked: 200, currency: .cny),
            accountID: account.id, occurredAt: Date(), source: .manual
        ))
        let claimed = try await store.fetchTransactions()
        XCTAssertEqual(claimed.count, 2)
        XCTAssertNotNil(transaction.id)

        // 2) **把版本压回 10** 再重开 —— 这才是真实场景：老库带着数据与子行升级到 11。
        //    （只重开一次不会触发 011：迁移在上面建库时已经跑完了，
        //     那样测不到"有子行的表重建"，等于没测。）
        try rawExecute("PRAGMA user_version = 10", at: path.path)
        let reopened = try LedgerStore(path: path.path)
        let reloaded = try await reopened.fetchTransactions()
        XCTAssertEqual(reloaded.count, 2, "重建表不能丢数据")
        XCTAssertTrue(reloaded.allSatisfy { $0.rawInput == nil && $0.receiptPath == nil })

        // 3) 新来源可写入（旧库的 CHECK 若还在，这里会失败）
        let recurring = try await reopened.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("mig011-recurring"),
            type: .expense, amount: Money(unchecked: 300, currency: .cny),
            accountID: account.id, occurredAt: Date(),
            rawInput: "房贷还款 300 每月15号", source: .recurring
        ))
        XCTAssertEqual(recurring.source, .recurring)
        XCTAssertEqual(recurring.rawInput, "房贷还款 300 每月15号")
    }
}

/// 直接用 sqlite3 命令行改 user_version（模拟"老库"）。测试专用。
private func rawExecute(_ sql: String, at path: String) throws {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [path, sql]
    try process.run()
    process.waitUntilExit()
    XCTAssertEqual(process.terminationStatus, 0, "sqlite3 执行失败：\(sql)")
}
