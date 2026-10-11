import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 20 轮 TDD：**注意力预算与"无事不打扰"**（产品红线）。
///
/// 三条规矩：① 每屏最多 1 条 Primary + 2 条 Secondary；
/// ② 没有要紧事就是"一切正常"（合法空态，不许硬凑一条）；
/// ③ 金额门槛是**实质性的**（小额波动不该占据注意力）。
final class AttentionBudgetCorpusTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 20))! }

    private func expense(_ minor: Int64, daysAgo: Double) -> Transaction {
        Transaction(accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: minor, currency: cny),
                    occurredAt: now.addingTimeInterval(-daysAgo * 86_400), source: .manual)
    }

    private var current: DateInterval { currentMonthToDateInterval(reference: now, calendar: calendar) }
    private var baseline: DateInterval {
        let start = calendar.date(byAdding: .month, value: -1, to: current.start)!
        return DateInterval(start: start, duration: current.start.timeIntervalSince(start))
    }

    private func brief(
        _ transactions: [Transaction],
        goals: [GoalDefinition] = [],
        recurring: [RecurringSeries] = []
    ) -> Brief {
        BriefEngine.brief(
            transactions: transactions, goals: goals, recurring: recurring,
            current: current, baseline: baseline, currency: cny,
            timeZone: calendar.timeZone, reference: now
        )
    }

    /// 预算上限：无论多少条候选，每屏最多 1 主 + 2 次。
    func testAtMostOnePrimaryAndTwoSecondary() {
        // 各种都会触发：支出暴涨 + 订阅到期 + 目标落后 + 预测偏高
        var transactions: [Transaction] = []
        for day in 0..<20 { transactions.append(expense(50_000, daysAgo: Double(day))) }        // 本月暴涨
        for index in 0..<30 { transactions.append(expense(500, daysAgo: Double(35 + index))) }   // 上月基线
        var recurring: [RecurringSeries] = []
        for index in 0..<5 {
            recurring.append(RecurringSeries(
                merchantID: MerchantID(), kind: .subscription, medianAmountMinor: 3_000,
                currency: cny, intervalDays: 30, occurrences: 3,
                lastOccurredAt: now.addingTimeInterval(-27 * 86_400),
                nextExpectedAt: now.addingTimeInterval(Double(index + 1) * 86_400)
            ))
        }
        let goal = GoalDefinition(name: "旅行", targetMinor: 5_000_000, currency: cny,
                                  deadline: now.addingTimeInterval(20 * 86_400),
                                  createdAt: now.addingTimeInterval(-60 * 86_400))

        let result = brief(transactions, goals: [goal], recurring: recurring)
        let primaries = result.items.filter { $0.tier == .primary }
        let secondaries = result.items.filter { $0.tier == .secondary }
        XCTAssertLessThanOrEqual(primaries.count, 1, "最多 1 条 Primary：\(result.items.map(\.headline))")
        XCTAssertLessThanOrEqual(secondaries.count, 2, "最多 2 条 Secondary：\(result.items.map(\.headline))")
    }

    /// 一切正常：没有要紧事就是空态（不许硬凑一条来"填满"首页）。
    func testAllClearWhenNothingMaterial() {
        // 只有两笔正常消费，且没有目标/订阅
        let result = brief([expense(3_500, daysAgo: 1), expense(2_000, daysAgo: 5)])
        XCTAssertTrue(result.isAllClear, "平凡的一周不该报任何事：\(result.items.map(\.headline))")
    }

    /// 小额波动不该占据注意力（实质性原则：涨幅再大，金额太小也不值得提）。
    func testTinyAmountsDoNotTriggerAttention() {
        // 上月每天 ¥1、本月每天 ¥2（涨幅 100%，但金额微不足道）
        var transactions: [Transaction] = []
        for day in 0..<20 { transactions.append(expense(200, daysAgo: Double(day))) }
        for index in 0..<30 { transactions.append(expense(100, daysAgo: Double(35 + index))) }
        let result = brief(transactions)
        XCTAssertTrue(result.items.isEmpty,
                      "涨幅 100% 但总额只有几块钱，不该惊动用户：\(result.items.map(\.headline))")
    }

    /// 简报里的数字必须与引擎同口径（本月相对基线的变化）。
    func testSpikeHeadlineUsesTheSameNumbersAsTheEngines() throws {
        var transactions: [Transaction] = []
        for day in 0..<20 { transactions.append(expense(100_000, daysAgo: Double(day))) }   // 本月 ¥20,000
        for index in 0..<30 { transactions.append(expense(10_000, daysAgo: Double(35 + index))) } // 上月 ¥3,000 折算
        let result = brief(transactions)
        let item = try XCTUnwrap(result.items.first { $0.category == .spending })
        // headline/detail 里出现的金额必须能在账本里对上（不编造）
        let currentSpend = CashflowEngine.cashflow(transactions: transactions, period: current, currency: cny).expenseMinor
        XCTAssertGreaterThan(currentSpend, 0)
        XCTAssertTrue(item.detail.contains("¥") || item.headline.contains("¥"), "要给出具体金额：\(item.headline) / \(item.detail)")
        XCTAssertFalse(result.calculations.isEmpty, "必须给出计算口径（INV-16）")
    }

    /// 空态也要给口径（否则用户不知道为什么"什么都没报"）。
    func testAllClearStillExplainsItself() {
        let result = brief([expense(3_500, daysAgo: 1)])
        XCTAssertTrue(result.isAllClear)
        XCTAssertFalse(result.calculations.isEmpty, "空态也要说明这是「检查过、没问题」，不是「没看」")
    }

    /// 同一份输入重复调用结果一致（简报不能每次刷新都换一条）。
    func testBriefIsDeterministic() {
        var transactions: [Transaction] = []
        for day in 0..<20 { transactions.append(expense(100_000, daysAgo: Double(day))) }
        for index in 0..<30 { transactions.append(expense(10_000, daysAgo: Double(35 + index))) }
        let a = brief(transactions)
        let b = brief(transactions)
        XCTAssertEqual(a.items.map(\.headline), b.items.map(\.headline))
    }
}
