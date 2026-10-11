import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 每周 Review（Chief-of-Staff v0 产品面）：30 秒读完，数字全部确定性。
final class WeeklyReviewTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    private func tx(_ type: TransactionType, _ yuan: Int64, daysAgo: Double) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: type,
            amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: reference.addingTimeInterval(-daysAgo * 86_400),
            source: .manual
        )
    }

    func testWeeklyNumbersAndChange() {
        var txs: [Transaction] = []
        // 本周（1-7 天前）：收入 20,000，支出 3,000
        txs.append(tx(.income, 20_000, daysAgo: 2))
        txs.append(tx(.expense, 3_000, daysAgo: 3))
        // 上周（8-14 天前）：支出 2,000
        txs.append(tx(.expense, 2_000, daysAgo: 10))
        // 转账不计入（Transfer Neutrality）
        txs.append(Transaction(
            accountID: AccountID(), destinationAccountID: AccountID(),
            type: .transfer, amount: Money(unchecked: 9_999 * 100, currency: cny),
            occurredAt: reference.addingTimeInterval(-1 * 86_400), source: .manual
        ))

        let review = WeeklyReviewEngine.weekly(
            transactions: txs, goals: [], recurring: [],
            reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let cashflowSection = review.sections.first { $0.title == "本周收支" }
        XCTAssertNotNil(cashflowSection)
        XCTAssertTrue(cashflowSection!.lines[0].contains("20,000") || cashflowSection!.lines[0].contains("20000"), cashflowSection!.lines[0])
        XCTAssertTrue(cashflowSection!.lines[0].contains("3,000") || cashflowSection!.lines[0].contains("3000"))
        // 变化：3,000 vs 2,000 → 多花 50%
        let change = review.sections.first { $0.title == "变化" }
        XCTAssertTrue(change!.lines[0].contains("50%"), change!.lines[0])
    }

    /// 两周都没有支出时，**不能说"持平"**——那是拿一个不存在的基线做比较（第 24 轮改）。
    /// 真正"安静持平"的场景（两周都有支出且接近）见 WeeklyReviewHonestyTests。
    func testQuietWeekDoesNotFabricateComparison() {
        let review = WeeklyReviewEngine.weekly(
            transactions: [tx(.expense, 100, daysAgo: 20)],
            goals: [], recurring: [],
            reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let change = review.sections.first { $0.title == "变化" }
        XCTAssertTrue(change!.lines[0].contains("无法比较"), change!.lines[0])
        XCTAssertFalse(change!.lines[0].contains("持平"), "没有基线就不该说持平")
    }

    func testGoalLineAndUpcomingSubscription() {
        let goalStart = calendar.date(from: DateComponents(year: 2026, month: 9, day: 1))!
        let goal = GoalDefinition(
            name: "应急金", targetMinor: 5_000_000, currency: cny,
            deadline: calendar.date(from: DateComponents(year: 2026, month: 12, day: 31))!,
            createdAt: goalStart
        )
        var txs: [Transaction] = [tx(.income, 8_000, daysAgo: 10), tx(.expense, 1_000, daysAgo: 10)]
        for day in 1...20 { txs.append(tx(.expense, 100, daysAgo: Double(21 - day))) }

        let icloud = MerchantID()
        let subCategory = CategoryID()
        var recurringTx: [Transaction] = []
        for offset in [85, 55, 25] {
            recurringTx.append(Transaction(
                accountID: AccountID(),
                type: .expense,
                amount: Money(unchecked: 600, currency: cny),
                occurredAt: reference.addingTimeInterval(Double(-offset) * 86_400),
                merchantID: icloud,
                categoryID: subCategory,
                source: .manual
            ))
        }
        txs.append(contentsOf: recurringTx)
        let recurring = RecurringEngine.detect(
            transactions: txs,
            categories: [CategoryRecord(id: subCategory, name: "订阅")],
            currency: cny, reference: reference
        )
        // 周期 [-85,-55,-25]：间隔 30 天，下次预期 = -25+30 = +5 天 → 落入 7 天预告
        let recurring2 = RecurringEngine.detect(
            transactions: recurringTx,
            categories: [CategoryRecord(id: subCategory, name: "订阅")],
            currency: cny, reference: reference
        )
        _ = recurring

        let review = WeeklyReviewEngine.weekly(
            transactions: txs, goals: [goal], recurring: recurring2,
            reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let goalSection = review.sections.first { $0.title == "目标" }
        XCTAssertNotNil(goalSection)
        XCTAssertTrue(goalSection!.lines[0].contains("应急金"))
        let upcoming = review.sections.first { $0.title == "下周预告" }
        XCTAssertTrue(upcoming!.lines[0].contains("订阅"), upcoming!.lines[0])
        XCTAssertTrue(upcoming!.lines[0].contains("天") || upcoming!.lines[0].contains("今天"))
    }

    /// 周报里的金额文本必须是**一处口径**：不能出现「¥¥」，也不能没有千分位。
    ///
    /// 真实缺陷：周报引擎的 helper 是 `fmt`（内部调 MoneyText，自带 ¥），
    /// 而调用点又写了 `"收入 ¥\(fmt(...))"` → 卡片上就是「收入 ¥¥6,282.50」。
    /// 这类问题在源码卫生测试里也守着，但这里从**输出**再守一道（用户看到的就是这串）。
    func testWeeklyReviewMoneyTextIsNotDoubled() {
        let txs = [
            Transaction(accountID: AccountID(), type: .income,
                        amount: Money(unchecked: 628_250, currency: cny),
                        occurredAt: reference.addingTimeInterval(-2 * 86_400), source: .manual),
            Transaction(accountID: AccountID(), type: .expense,
                        amount: Money(unchecked: 123_456, currency: cny),
                        occurredAt: reference.addingTimeInterval(-3 * 86_400), source: .manual),
        ]
        let review = WeeklyReviewEngine.weekly(
            transactions: txs, goals: [], recurring: [],
            reference: reference, currency: cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let allLines = review.sections.flatMap(\.lines)
        XCTAssertFalse(allLines.isEmpty, "周报应该至少有一节")
        for line in allLines {
            XCTAssertFalse(line.contains("¥¥"), "周报金额出现了双货币符号：\(line)")
            XCTAssertFalse(line.contains("¥-"), "负号要在 ¥ 之前：\(line)")
        }
        // 千分位要在（否则 "¥6282.50" 与首页的 "¥6,282.50" 又不一致）
        XCTAssertTrue(allLines.contains { $0.contains("¥6,282.50") },
                      "周报金额应与全 App 同口径（含千分位）：\(allLines)")
    }
}
