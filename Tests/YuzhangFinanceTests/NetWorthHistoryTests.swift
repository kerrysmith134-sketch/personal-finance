import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 净值历史：单遍重放出每周净值（外币隔离、签名求和、指针只前进）。
final class NetWorthHistoryTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    private func effect(_ account: Account, _ direction: EffectDirection, _ yuan: Int64) -> EconomicEffect {
        EconomicEffect(accountID: account.id, direction: direction,
                       amount: Money(unchecked: yuan * 100, currency: cny))
    }

    func testWeeklyNetWorthReflectsEvents() {
        let cash = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 1_000_000)
        let card = Account(name: "信用卡", type: .creditCard, currency: cny, initialBalanceMinor: 0)
        // 第 1 周内：刷卡 ¥2,000（卡余额 → −2,000）；第 3 周内：现金收入 ¥5,000
        let events = [
            EconomicEvent(transactionID: TransactionID(), type: .expense,
                          effects: [effect(card, .decrease, 2_000)],
                          occurredAt: reference.addingTimeInterval(-13 * 86_400)),
            EconomicEvent(transactionID: TransactionID(), type: .income,
                          effects: [effect(cash, .increase, 5_000)],
                          occurredAt: reference.addingTimeInterval(-2 * 86_400)),
        ]
        let history = NetWorthHistoryEngine.history(
            accounts: [cash, card], events: events, weeks: 4,
            reference: reference, currency: cny
        )
        XCTAssertEqual(history.count, 5, "4 周 + 当前 = 5 个点")
        // 边界 = [−28d, −21d, −14d, −7d, 0]
        // 最早点（−28d，事件未发生）：现金 10,000 + 卡 0 = 10,000
        XCTAssertEqual(history.first?.netWorthMinor, 1_000_000)
        // −14d：刷卡发生在 −13d，尚未应用
        XCTAssertEqual(history[2].netWorthMinor, 1_000_000)
        // −7d：刷卡（−13d）已应用 → 10,000 − 2,000 = 8,000（信用卡负余额计入净值）
        XCTAssertEqual(history[3].netWorthMinor, 800_000)
        // 当前：收入（−2d）到账 → 8,000 + 5,000 = 13,000
        XCTAssertEqual(history.last?.netWorthMinor, 1_300_000)
    }

    /// 单遍语义：事件按时间排序后指针只前进，乱序输入不破坏结果。
    func testUnsortedEventsProduceSameResult() {
        let cash = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 0)
        let e1 = EconomicEvent(transactionID: TransactionID(), type: .income,
                               effects: [effect(cash, .increase, 1_000)],
                               occurredAt: reference.addingTimeInterval(-20 * 86_400))
        let e2 = EconomicEvent(transactionID: TransactionID(), type: .income,
                               effects: [effect(cash, .increase, 2_000)],
                               occurredAt: reference.addingTimeInterval(-5 * 86_400))
        let forward = NetWorthHistoryEngine.history(accounts: [cash], events: [e1, e2], weeks: 4,
                                                    reference: reference, currency: cny)
        let backward = NetWorthHistoryEngine.history(accounts: [cash], events: [e2, e1], weeks: 4,
                                                     reference: reference, currency: cny)
        XCTAssertEqual(forward, backward, "输入顺序不影响结果（引擎内部排序）")
        XCTAssertEqual(forward.last?.netWorthMinor, 300_000)
    }

    func testForeignCurrencyAccountsExcluded() {
        let cash = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 1_000_000)
        var jpy = Account(name: "日元", type: .bank, currency: .jpy, initialBalanceMinor: 999_999_000)
        let history = NetWorthHistoryEngine.history(accounts: [cash, jpy], events: [], weeks: 2,
                                                    reference: reference, currency: cny)
        XCTAssertEqual(history.last?.netWorthMinor, 1_000_000, "外币账户不并入人民币净值")
        _ = jpy
    }
}
