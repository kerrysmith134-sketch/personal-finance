import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 周期/订阅检测 + AI Brief（注意力预算）。全部确定性。
final class RecurringAndBriefTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    private func date(_ month: Int, _ day: Int) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!
    }

    private func expense(_ yuan: Int64, _ month: Int, _ day: Int, merchant: MerchantID? = nil, category: CategoryID? = nil, note: String? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: .expense,
            amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: date(month, day),
            merchantID: merchant,
            categoryID: category,
            note: note,
            source: .manual
        )
    }

    // MARK: RecurringEngine

    func testDetectsMonthlyRecurring() {
        let landlord = MerchantID()
        let merchantCategory = CategoryID()
        var txs: [Transaction] = []
        for (month, day) in [(7, 6), (8, 5), (9, 6)] {
            txs.append(expense(3_500, month, day, merchant: landlord, category: merchantCategory))
        }
        let categories = [CategoryRecord(id: merchantCategory, name: "住房")]
        let series = RecurringEngine.detect(transactions: txs, categories: categories, currency: cny, reference: reference)
        XCTAssertEqual(series.count, 1)
        XCTAssertEqual(series.first?.merchantID, landlord)
        XCTAssertEqual(series.first?.medianAmountMinor, 350_000)
        XCTAssertEqual(series.first?.intervalDays, 31) // [30, 32] 的中位数
        XCTAssertEqual(series.first?.kind, .recurringBill)
        // 下次预期 = 9-6 + 29 天 ≈ 10-5（已过期也如实给出）
        XCTAssertNotNil(series.first?.nextExpectedAt)
    }

    func testDetectsSubscriptionByCategory() {
        let apple = MerchantID()
        let subCategory = CategoryID()
        var txs: [Transaction] = []
        for day in [3, 33, 63] { // 每 30 天
            txs.append(Transaction(
                accountID: AccountID(),
                type: .expense,
                amount: Money(unchecked: 600, currency: cny),
                occurredAt: date(8, 1).addingTimeInterval(Double(day - 3) * 86_400),
                merchantID: apple,
                categoryID: subCategory,
                source: .manual
            ))
        }
        let categories = [CategoryRecord(id: subCategory, name: "订阅")]
        let series = RecurringEngine.detect(transactions: txs, categories: categories, currency: cny, reference: reference)
        XCTAssertEqual(series.count, 1)
        XCTAssertEqual(series.first?.kind, .subscription)
        XCTAssertEqual(series.first?.medianAmountMinor, 600)
        XCTAssertEqual(series.first?.intervalDays, 30)
    }

    func testIrregularAmountsNotDetected() {
        let shop = MerchantID()
        var txs: [Transaction] = []
        for (amount, day) in [(Int64(100), 6), (Int64(5_000), 36), (Int64(800), 66)] {
            txs.append(expense(amount, 8, day, merchant: shop))
        }
        let series = RecurringEngine.detect(transactions: txs, categories: [], currency: cny, reference: reference)
        XCTAssertTrue(series.isEmpty, "金额波动 >20% 不算周期")
    }

    func testTooFewOccurrencesNotDetected() {
        let shop = MerchantID()
        let series = RecurringEngine.detect(
            transactions: [expense(50, 8, 3, merchant: shop), expense(50, 9, 3, merchant: shop)],
            categories: [], currency: cny, reference: reference
        )
        XCTAssertTrue(series.isEmpty)
    }

    // MARK: BriefEngine（注意力预算）

    private let currentWindow = DateInterval(start: Date(timeIntervalSince1970: 0), duration: 1) // 占位，测试中重写

    func testAllClearWhenQuiet() {
        let brief = BriefEngine.brief(
            transactions: [expense(100, 10, 15)],
            goals: [], recurring: [],
            current: DateInterval(start: date(10, 1), duration: 20 * 86_400),
            baseline: DateInterval(start: date(9, 1), duration: 30 * 86_400),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            reference: reference
        )
        XCTAssertTrue(brief.isAllClear, "「一切正常」是合法且高质量的状态")
    }

    func testSpikeBecomesPrimaryWithContribution() {
        var txs: [Transaction] = []
        for day in 1...30 { txs.append(expense(1_000, 9, day)) }        // 基线 30×1000
        for day in 12...19 { txs.append(expense(5_000, 10, day)) }      // 当前 8×5000，日均×5
        let brief = BriefEngine.brief(
            transactions: txs,
            goals: [], recurring: [],
            current: DateInterval(start: date(10, 1), duration: 20 * 86_400),
            baseline: DateInterval(start: date(9, 1), duration: 30 * 86_400),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            reference: reference
        )
        let primary = brief.items.first { $0.tier == .primary }
        XCTAssertEqual(primary?.category, .spending)
        XCTAssertTrue(primary?.headline.contains("高") ?? false)
    }

    func testAttentionBudgetCapsToOnePrimaryTwoSecondary() {
        var txs: [Transaction] = []
        for day in 1...30 { txs.append(expense(1_000, 9, day)) }
        for day in 12...19 { txs.append(expense(4_000, 10, day)) } // spike primary + forecast secondary
        // 两个 offTrack 目标（primary 候选）→ 只保留 1 个 primary
        let goalStart = date(10, 1)
        let farDeadline = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31))!
        let goals = [
            GoalDefinition(name: "目标A", targetMinor: 10_000_000, currency: cny, deadline: farDeadline, createdAt: goalStart),
            GoalDefinition(name: "目标B", targetMinor: 10_000_000, currency: cny, deadline: farDeadline, createdAt: goalStart),
        ]
        let brief = BriefEngine.brief(
            transactions: txs,
            goals: goals, recurring: [],
            current: DateInterval(start: date(10, 1), duration: 20 * 86_400),
            baseline: DateInterval(start: date(9, 1), duration: 30 * 86_400),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            reference: reference
        )
        let primaries = brief.items.filter { $0.tier == .primary }
        let secondaries = brief.items.filter { $0.tier == .secondary }
        XCTAssertLessThanOrEqual(primaries.count, 1, "注意力预算：最多 1 条 Primary")
        XCTAssertLessThanOrEqual(secondaries.count, 2, "注意力预算：最多 2 条 Secondary")
        XCTAssertFalse(brief.isAllClear)
    }

    func testGoalOffTrackIsPrimary() {
        let goalStart = date(10, 1)
        let deadline = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31))!
        let goal = GoalDefinition(name: "存 3 万", targetMinor: 3_000_000, currency: cny, deadline: deadline, createdAt: goalStart)
        let brief = BriefEngine.brief(
            transactions: [incomeTx(1_500, day: 2), expense(1_000, 10, 5)], // 19 天净存 500 → offTrack
            goals: [goal], recurring: [],
            current: DateInterval(start: date(10, 1), duration: 20 * 86_400),
            baseline: DateInterval(start: date(9, 1), duration: 30 * 86_400),
            currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            reference: reference
        )
        let primary = brief.items.filter { $0.tier == .primary }
        XCTAssertEqual(primary.count, 1)
        XCTAssertEqual(primary.first?.category, .goal)
        XCTAssertTrue(primary.first?.headline.contains("落后") ?? false)
    }

    private func incomeTx(_ yuan: Int64, day: Int) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: .income,
            amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: date(10, day),
            source: .manual
        )
    }
}
