import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C-45 严格版：**类型即证明**——发布路径只接受 `VerifiedEvents`，它只能由检查过完整性的入口构造。
final class VerifiedReplayTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func fixture() -> (accounts: [Account], events: [EconomicEvent]) {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        let event = EconomicEvent(
            transactionID: TransactionID(), type: .expense,
            effects: [EconomicEffect(accountID: account.id, direction: .decrease,
                                     amount: Money(unchecked: 30_000, currency: .cny))],
            occurredAt: now
        )
        return ([account], [event])
    }

    func testVerifiedEventsRejectsDegradedIntegrity() {
        let f = fixture()
        let degraded = LedgerIntegritySummary(skippedEvents: 2, unknownEventTypes: 1)
        XCTAssertNil(
            VerifiedEvents(events: f.events, ledgerVersion: 3, integrity: degraded),
            "完整性不干净时不能构造出 VerifiedEvents——这就是类型级门禁"
        )
    }

    func testVerifiedReplayPassesOnCleanLedger() throws {
        let f = fixture()
        let verified = try XCTUnwrap(VerifiedEvents(
            events: f.events, ledgerVersion: 3, integrity: .clean
        ))
        let state = try FinancialStateEngine.replayVerified(verified, accounts: f.accounts)
        XCTAssertEqual(state.balance(of: f.accounts[0].id)?.minorUnits, 70_000)
        XCTAssertEqual(state.ledgerVersion, 3)
    }

    /// 纯 `replay` 仍然可以算"残缺余额"——诊断/修复需要它，性质测试也依赖它。
    func testPureReplayStillWorksForDiagnostics() throws {
        let f = fixture()
        let state = try FinancialStateEngine.replay(
            accounts: f.accounts, events: f.events, ledgerVersion: 3
        )
        XCTAssertEqual(state.balance(of: f.accounts[0].id)?.minorUnits, 70_000)
    }
}
