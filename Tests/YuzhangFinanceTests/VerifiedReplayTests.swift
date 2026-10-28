import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C-45 的技术结论落地：`replay` 保持纯函数（性质测试/诊断用），
/// 生产发布路径用 `replayVerified` 默认 fail-closed。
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

    func testVerifiedReplayPassesOnCleanLedger() throws {
        let f = fixture()
        let state = try FinancialStateEngine.replayVerified(
            accounts: f.accounts, events: f.events, ledgerVersion: 3, integrity: .clean
        )
        XCTAssertEqual(state.balance(of: f.accounts[0].id)?.minorUnits, 70_000)
        XCTAssertEqual(state.ledgerVersion, 3)
    }

    /// 有坏行被隔离 → 发布路径必须失败，而不是给出"看起来正常"的余额。
    func testVerifiedReplayFailsOnDegradedLedger() {
        let f = fixture()
        let degraded = LedgerIntegritySummary(skippedEvents: 2, unknownEventTypes: 1)
        XCTAssertThrowsError(try FinancialStateEngine.replayVerified(
            accounts: f.accounts, events: f.events, ledgerVersion: 3, integrity: degraded
        )) { error in
            guard case FinancialStateError.degradedLedger(let reason)? = error as? FinancialStateError else {
                return XCTFail("期望 degradedLedger，实际 \(error)")
            }
            XCTAssertTrue(reason.contains("无法识别") || reason.contains("隔离"), reason)
        }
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
