import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 19 轮 TDD：**预测的诚实性**。
///
/// 预测卡上的数字会被用户当成"接下来会花这么多"。三件事必须成立：
/// 分位数有序、同输入同输出（可复现）、以及**不因为窗口里有"还没开始记账的日子"而系统性低估**。
final class ForecastHonestyTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var now: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 20))! }

    private func expense(_ minor: Int64, daysAgo: Double, type: TransactionType = .expense) -> Transaction {
        Transaction(accountID: AccountID(), type: type,
                    amount: Money(unchecked: minor, currency: cny),
                    occurredAt: now.addingTimeInterval(-daysAgo * 86_400), source: .manual)
    }

    private func forecast(_ transactions: [Transaction], days: Int = 30) -> ExpenseForecast? {
        ForecastEngine.expenseForecast(
            transactions: transactions, reference: now, days: days, currency: cny
        )
    }

    /// 分位数必须有序（乱序会让"区间 P10~P90"倒过来显示）。
    func testPercentilesAreOrdered() throws {
        let transactions = (0..<20).map { expense(Int64(1_000 + $0 * 300), daysAgo: Double($0)) }
        let result = try XCTUnwrap(forecast(transactions))
        XCTAssertLessThanOrEqual(result.p10Minor, result.p50Minor)
        XCTAssertLessThanOrEqual(result.p50Minor, result.p90Minor)
        XCTAssertGreaterThan(result.p90Minor, 0)
    }

    /// 同输入 → 同输出（seed 由输入快照派生；否则每次刷新数字都在跳）。
    func testForecastIsReproducible() throws {
        let transactions = (0..<20).map { expense(Int64(1_000 + $0 * 300), daysAgo: Double($0)) }
        let a = try XCTUnwrap(forecast(transactions))
        let b = try XCTUnwrap(forecast(transactions))
        XCTAssertEqual(a.p50Minor, b.p50Minor)
        XCTAssertEqual(a.seed, b.seed)
        XCTAssertEqual(a.inputSnapshot, b.inputSnapshot)
    }

    /// **只记了 10 天账的用户**不能因为窗口里另外 20 天"还没开始记"而被低估 3 倍。
    /// （日均 = 总额 ÷ 有账的天数，不是 ÷ 整个回看窗口。）
    func testShortHistoryIsNotDilutedByPreHistoryDays() throws {
        // 只有最近 10 天有账，每天 10,000 分（¥100）；前 20 天还没有这笔账之前的历史
        let transactions = (0..<10).map { expense(10_000, daysAgo: Double($0)) }
        let result = try XCTUnwrap(forecast(transactions, days: 30))
        // 日均 ¥100 → 30 天约 ¥3,000；若按 30 天窗口摊，会得到约 ¥1,000（低 3 倍）
        XCTAssertGreaterThanOrEqual(result.p50Minor, 200_000,
                                    "30 天预计应接近 ¥3,000（日均 ¥100 × 30），不该被空白天数摊薄：\(result.p50Minor)")
        XCTAssertLessThanOrEqual(result.basedOnDays, 11, "basedOnDays 应反映真实有账的天数")
    }

    /// 退款要冲减预测口径（与"支出 = 支出 − 退款"这条全项目口径一致）。
    func testRefundsReduceTheForecast() throws {
        let gross = (0..<20).map { expense(10_000, daysAgo: Double($0)) }
        let withRefund = gross + [expense(5_000, daysAgo: 1, type: .refund)]
        let base = try XCTUnwrap(forecast(gross))
        let netted = try XCTUnwrap(forecast(withRefund))
        XCTAssertLessThan(netted.p50Minor, base.p50Minor,
                          "有退款时预计支出应更低（退款冲减支出是既定口径）：\\(base.p50Minor) vs \\(netted.p50Minor)")
    }

    /// 冷启动：不足 7 天不出预测（不基于一两天的数据给结论）。
    func testColdStartReturnsNil() {
        let fresh = [expense(10_000, daysAgo: 0.5), expense(12_000, daysAgo: 1.5)]
        XCTAssertNil(forecast(fresh), "两天的数据不该给 30 天预测")
    }

    /// 外币不并入本币预测。
    func testForeignCurrencyIsExcluded() throws {
        let usd = Transaction(accountID: AccountID(), type: .expense,
                              amount: Money(unchecked: 100_000, currency: .usd),
                              occurredAt: now.addingTimeInterval(-2 * 86_400), source: .manual)
        let cnyRows = (0..<15).map { expense(10_000, daysAgo: Double($0) + 1) }
        let result = try XCTUnwrap(forecast(cnyRows + [usd]))
        let onlyCNY = try XCTUnwrap(forecast(cnyRows))
        XCTAssertEqual(result.p50Minor, onlyCNY.p50Minor, "美元支出不该进人民币预测")
    }
}
