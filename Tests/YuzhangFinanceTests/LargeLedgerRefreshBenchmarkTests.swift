import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 刷新路径的量级基准（不是精确基准）：账本 10 万笔时
/// **快照构建（重放）+ 节奏计算** 仍应在秒级完成，否则首页刷新会卡。
///
/// 为什么要有这条：`readLedgerSnapshot` 现在同事务读事件表（阶段 L），
/// 而 `SpendingPace` 会被调用多次——数字变大时最先坏的就是这里。
final class LargeLedgerRefreshBenchmarkTests: XCTestCase {
    private let reference = Date(timeIntervalSince1970: 1_760_000_000)

    func testRefreshPathOnHundredThousandTransactions() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000_000)
        var transactions: [Transaction] = []
        var events: [EconomicEvent] = []
        transactions.reserveCapacity(100_000)
        events.reserveCapacity(100_000)
        for index in 0..<100_000 {
            let amount = Int64(100 + index % 9_000)
            let at = reference.addingTimeInterval(-Double(index) * 60)
            transactions.append(Transaction(
                accountID: account.id, type: .expense,
                amount: Money(unchecked: amount, currency: .cny),
                occurredAt: at, source: .manual
            ))
            events.append(EconomicEvent(
                transactionID: TransactionID(), type: .expense,
                effects: [EconomicEffect(accountID: account.id, direction: .decrease,
                                         amount: Money(unchecked: amount, currency: .cny))],
                occurredAt: at
            ))
        }

        let clock = ContinuousClock()
        let elapsed = clock.measure {
            _ = try? FinancialSnapshotBuilder.build(
                accounts: [account], events: events, ledgerVersion: 1,
                integrity: .clean, now: reference
            )
            _ = SpendingPace.dailyExpense(transactions: transactions, reference: reference, currency: .cny)
            _ = SpendingPace.dailyExpenseVolatility(transactions: transactions, reference: reference, currency: .cny)
        }
        // 10 万笔：重放 + 3 次节奏计算。给足余量（CI 机器比本机慢），量级守卫为主。
        XCTAssertLessThan(elapsed, Duration.seconds(5),
                          "10 万笔刷新路径耗时 \(elapsed)——量级异常（可能退化成嵌套扫描或逐笔查询）")
    }
}
