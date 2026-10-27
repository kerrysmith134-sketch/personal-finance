import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// P0-3：财务状态快照（余额唯一来源 + 完整性传播 + 版本绑定）。
final class FinancialSnapshotTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func account(_ name: String, _ type: AccountType = .cash,
                         _ currency: CurrencyCode = .cny, initial: Int64 = 0,
                         status: AccountStatus = .active) -> Account {
        Account(name: name, type: type, currency: currency,
                initialBalanceMinor: initial, status: status)
    }
    private func event(_ type: EconomicEventType, effects: [(AccountID, EffectDirection, Int64)],
                       at date: Date, currency: CurrencyCode = .cny) -> EconomicEvent {
        EconomicEvent(
            transactionID: TransactionID(), type: type,
            effects: effects.map {
                EconomicEffect(accountID: $0.0, direction: $0.1,
                               amount: Money(unchecked: $0.2, currency: currency))
            },
            occurredAt: date
        )
    }

    /// 余额必须包含**全部历史**（跨月结转 + 校准），而不是"期初 + 本月净流"。
    func testSnapshotBalanceIncludesAllHistoryAndAdjustments() throws {
        let cash = account("现金", .cash, .cny, initial: 100_000)
        let lastMonth = now.addingTimeInterval(-45 * 86_400)
        let events = [
            // 上月：工资 +50,000（如果只看本月，这笔会被丢掉）
            event(.income, effects: [(cash.id, .increase, 50_000)], at: lastMonth),
            // 本月：消费 -12,000
            event(.expense, effects: [(cash.id, .decrease, 12_000)], at: now),
            // 校准：+300（adjustment 的方向在事件里，只有重放才能算对）
            event(.adjustment, effects: [(cash.id, .increase, 300)], at: now),
        ]
        let snapshot = try FinancialSnapshotBuilder.build(
            accounts: [cash], events: events, ledgerVersion: 7, now: now
        )
        // 100,000 + 50,000 - 12,000 + 300 = 138,300
        XCTAssertEqual(snapshot.balance(of: cash.id), 138_300)
        XCTAssertEqual(snapshot.cashTotalMinor, 138_300)
        XCTAssertEqual(snapshot.ledgerVersion, 7)
        XCTAssertEqual(snapshot.completeness, .complete)
    }

    /// 完整性必须传播：有坏行被隔离 → degraded（上层不得当确定结论发布）。
    func testSnapshotIsDegradedWhenIntegrityIsNotClean() throws {
        let cash = account("现金", initial: 10_000)
        let integrity = LedgerIntegritySummary(skippedEvents: 1, unknownEventTypes: 1)
        let snapshot = try FinancialSnapshotBuilder.build(
            accounts: [cash], events: [], ledgerVersion: 1, integrity: integrity, now: now
        )
        XCTAssertEqual(snapshot.completeness, .degraded)
        XCTAssertFalse(snapshot.findings.isEmpty, "必须能说清楚哪里不完整")
        XCTAssertFalse(snapshot.isTrustworthy)
    }

    /// 现金合计只加**本位币现金类**账户：多币种直接相加是审计 C-01 的 P0。
    func testCashTotalExcludesNonCNYAndArchivedAccounts() throws {
        let cnyCash = account("现金", .cash, .cny, initial: 10_000)
        let usdCash = account("美元现金", .cash, .usd, initial: 99_999)
        let archived = account("旧卡", .bank, .cny, initial: 55_555, status: .archived)
        let snapshot = try FinancialSnapshotBuilder.build(
            accounts: [cnyCash, usdCash, archived], events: [], ledgerVersion: 1, now: now
        )
        XCTAssertEqual(snapshot.cashTotalMinor, 10_000)
        // 但每个账户的余额仍然算出来（历史事件可能落在它们身上）
        XCTAssertEqual(snapshot.balance(of: usdCash.id), 99_999)
        XCTAssertEqual(snapshot.balance(of: archived.id), 55_555)
    }

    /// 合计溢出必须抛错，不能截断。
    func testCashTotalOverflowThrows() {
        let big = Int64.max
        let a = account("A", .cash, .cny, initial: big)
        let b = account("B", .cash, .cny, initial: big)
        XCTAssertThrowsError(
            try FinancialSnapshotBuilder.build(accounts: [a, b], events: [], ledgerVersion: 1, now: now)
        ) { error in
            XCTAssertEqual(error as? LedgerError, .amountOverflow)
        }
    }
}
