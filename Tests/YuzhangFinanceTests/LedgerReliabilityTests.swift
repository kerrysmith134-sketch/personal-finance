import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// 阶段 B 前的一批"数据可信"修复的回归测试。
///
/// 每条都对应审计核实报告里的一个具体断言（编号见注释），
/// 且都不是"正常路径能跑通"，而是**制造失败/边界**证明行为可预期。
final class LedgerReliabilityTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> LedgerStore {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        return store
    }

    private func makePipeline(_ store: LedgerStore) -> RecordPipeline {
        RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: SystemClock(), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    // MARK: - A-06：空结果仍是"没有数据"，不是错误

    /// 修 A-06 时把 `rows/queryRow` 的 `SQLITE_DONE` 与错误区分开了。
    /// 这条守住另一半语义：**真的没有数据** 不能变成抛错（否则每个空列表都会炸）。
    func testEmptyQueryIsStillNotAnError() async throws {
        let store = try await makeStore()
        let rows = try await store.rowsForTesting("SELECT 1 AS v WHERE 0")
        XCTAssertTrue(rows.isEmpty)
    }

    // MARK: - A-15：备份恢复必须推进账本版本

    func testRestoreAdvancesLedgerVersion() async throws {
        let source = try await makeStore()
        let account = try await source.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000
        )
        _ = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("restore-src-1"), type: .expense,
            amount: Money(unchecked: 2_000, currency: .cny), accountID: account.id,
            occurredAt: ref, source: .manual
        ))
        let accounts = try await source.fetchAccounts()
        let transactions = try await source.fetchTransactions()
        let events = try await source.fetchEvents()

        let target = try await makeStore()
        let versionBefore = try await target.currentLedgerVersion()

        let first = try await target.restoreBackup(
            accounts: accounts, transactions: transactions, events: events
        )
        XCTAssertGreaterThan(first.insertedTotal, 0)
        XCTAssertTrue(first.advancedLedgerVersion, "有新增数据就必须推进版本")
        XCTAssertEqual(first.resultingLedgerVersion, versionBefore + 1)

        let afterFirst = try await target.currentLedgerVersion()
        XCTAssertEqual(afterFirst, versionBefore + 1, "恢复后版本必须 +1（否则缓存/Widget 认为数据没变）")

        // 重复导入同一份备份：没有新增 → 版本不能动（单调性不被无变化操作打破）
        let second = try await target.restoreBackup(
            accounts: accounts, transactions: transactions, events: events
        )
        XCTAssertEqual(second.insertedTotal, 0)
        XCTAssertFalse(second.advancedLedgerVersion)
        let afterSecond = try await target.currentLedgerVersion()
        XCTAssertEqual(afterSecond, afterFirst, "重复导入不能推进版本")
    }

    // MARK: - A-14：校准在"多账户 + 有转账"时必须可用

    /// 修复前：`replay(accounts: [account], events: 全量)` —— 只要其它账户有事件
    /// （转账必然有两个账户的效应），`replay` 就抛 `unknownAccount`，
    /// 校准对多账户用户**完全不可用**。既有测试只覆盖单账户，正好漏掉。
    func testCalibrationWorksWithMultipleAccountsAndTransfer() async throws {
        let store = try await makeStore()
        let wallet = try await store.createAccount(
            name: "支付宝", type: .eWallet, currency: .cny, initialBalanceMinor: 100_000
        )
        let bank = try await store.createAccount(
            name: "招商银行", type: .bank, currency: .cny, initialBalanceMinor: 200_000
        )
        // 一笔转账：两个账户都有经济效应
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("calib-transfer-1"), type: .transfer,
            amount: Money(unchecked: 30_000, currency: .cny),
            accountID: bank.id, destinationAccountID: wallet.id,
            occurredAt: ref, source: .manual
        ))

        let pipeline = makePipeline(store)
        // 支付宝：100000 + 30000 = 130000；声明实际 131_234 → 应补 +1234
        let outcome = try await pipeline.calibrateBalance(
            accountID: wallet.id, expectedMinor: 131_234
        )
        guard case .recorded(let delta, let direction, _) = outcome else {
            return XCTFail("多账户场景下校准必须能用，实际：\(outcome)")
        }
        XCTAssertEqual(delta, 1_234)
        XCTAssertEqual(direction, .increase)

        // 校准后余额 = 用户声明值
        let all = try await store.fetchAccounts()
        let events = try await store.fetchEvents()
        let state = try FinancialStateEngine.replay(accounts: all, events: events, ledgerVersion: 0)
        XCTAssertEqual(state.balance(of: wallet.id)?.minorUnits, 131_234)
        // 另一个账户不受影响
        XCTAssertEqual(state.balance(of: bank.id)?.minorUnits, 170_000)
    }

    // MARK: - A-21：差额溢出必须显式失败，不能截断

    func testCalibrationOverflowIsRejectedNotTruncated() async throws {
        let store = try await makeStore()
        // 让余额为负（支出大于期初）：这样 expected - current 会越界
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000
        )
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("calib-overflow-1"), type: .expense,
            amount: Money(unchecked: 5_000, currency: .cny), accountID: account.id,
            occurredAt: ref, source: .manual
        ))
        let pipeline = makePipeline(store)
        do {
            _ = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: Int64.max)
            XCTFail("差额溢出必须报错，而不是写出一个看起来正常的金额")
        } catch let error as LedgerError {
            XCTAssertEqual(error, .amountOverflow)
        }
    }
}
