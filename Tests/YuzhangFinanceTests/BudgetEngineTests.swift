import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 分类预算引擎：进度判断要结合月内节奏（月中花 60% 不等于超支），
/// 输出可给账本页/控制塔/Ask 三处复用。
final class BudgetEngineTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }
    private let food = CategoryID()
    private let transit = CategoryID()

    private func tx(_ yuan: Int64, day: Int, category: CategoryID) -> Transaction {
        let date = calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 12))!
        return Transaction(accountID: AccountID(), type: .expense,
                           amount: Money(unchecked: yuan * 100, currency: cny),
                           occurredAt: date, categoryID: category, source: .manual)
    }

    private func statuses(transactions: [Transaction], budgets: [CategoryBudget]) -> [CategoryBudgetStatus] {
        BudgetEngine.statuses(
            transactions: transactions, categories: [
                CategoryRecord(id: food, name: "餐饮"), CategoryRecord(id: transit, name: "交通"),
            ],
            budgets: budgets, reference: reference, currency: cny, calendar: calendar
        )
    }

    /// 10 月 20 日 = 月内进度 65%。花 60% 属于正常节奏。
    func testOnTrackWhenSpendingMatchesMonthProgress() {
        let result = statuses(
            transactions: [tx(600, day: 5, category: food)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        XCTAssertEqual(result.first?.pace, .onTrack, "20 号花掉 60% 不该报警")
        XCTAssertEqual(result.first?.usagePercent ?? 0, 0.6, accuracy: 0.001)
    }

    /// 进度 65%、已花 80% → 偏快（超进度 10pt 以上）
    func testWatchWhenSpendingOutpacesProgress() {
        let result = statuses(
            transactions: [tx(800, day: 10, category: food)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        XCTAssertEqual(result.first?.pace, .watch)
    }

    func testOverWhenExceedingBudget() {
        let result = statuses(
            transactions: [tx(1_200, day: 10, category: food)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        XCTAssertEqual(result.first?.pace, .over)
        XCTAssertEqual(result.first?.overMinor, 20_000, "超支 ¥200")
        XCTAssertEqual(result.first?.remainingMinor, 0)
        XCTAssertEqual(result.first?.suggestedDailyRemainingMinor, 0, "超支后每日可花为 0")
    }

    func testProjectedMonthEndExtrapolatesCurrentPace() {
        // 20 号（进度 65%）花了 650 → 外推月末 ≈ 1000
        let result = statuses(
            transactions: [tx(650, day: 10, category: food)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 200_000)]
        )
        XCTAssertEqual(result.first?.projectedMonthEndMinor ?? 0, 100_000, accuracy: 6_000)
    }

    func testSuggestedDailyRemaining() {
        // 预算 1000，已花 300，剩 700；10 月 20 日起还有 12 天
        let result = statuses(
            transactions: [tx(300, day: 10, category: food)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        XCTAssertEqual(result.first?.suggestedDailyRemainingMinor ?? 0, 70_000 / 12, accuracy: 2)
    }

    /// 退款冲减支出（与账本其他口径一致）。
    func testRefundOffsetsSpending() {
        let refund = Transaction(accountID: AccountID(), type: .refund,
                                 amount: Money(unchecked: 2_000, currency: cny),   // ¥20
                                 occurredAt: reference.addingTimeInterval(-86_400),
                                 categoryID: food, source: .manual)
        let result = statuses(
            transactions: [tx(100, day: 15, category: food), refund],   // ¥100
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        XCTAssertEqual(result.first?.spentMinor, 8_000, "¥100 − 退款 ¥20 = ¥80")
    }

    func testOnlyBudgetedCategoriesReturned() {
        let result = statuses(
            transactions: [tx(100, day: 15, category: food), tx(50, day: 15, category: transit)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        XCTAssertEqual(result.count, 1, "未设预算的分类不参与")
        XCTAssertEqual(result.first?.categoryName, "餐饮")
    }

    // MARK: 控制塔联动

    func testOverBudgetBecomesP2Candidate() {
        let result = statuses(
            transactions: [tx(1_200, day: 10, category: food)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        let candidates = BudgetEngine.candidates(from: result)
        XCTAssertEqual(candidates.count, 1)
        XCTAssertEqual(candidates.first?.priority, .p2, "预算超支是 P2：不碰硬约束，不该喊成紧急事故")
        XCTAssertTrue(candidates.first?.title.contains("已超预算") == true)
    }

    func testOnTrackProducesNoCandidate() {
        let result = statuses(
            transactions: [tx(300, day: 5, category: food)],
            budgets: [CategoryBudget(categoryID: food, monthlyMinor: 100_000)]
        )
        XCTAssertTrue(BudgetEngine.candidates(from: result).isEmpty, "正常节奏不该产生任何打扰")
    }
}
