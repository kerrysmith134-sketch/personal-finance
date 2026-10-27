import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// 复核报告里的三条**完全没人碰过**的数据可信缺陷（C-47 / C-42），
/// 以及"元数据写入必须推进版本"（A-12/A-22）与"恢复不留幽灵账"（A-17）。
final class IntegrityQuarantineAndVersionTests: XCTestCase {
    private var store: LedgerStore!
    private var account: Account!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true
        )
    }

    private func record(_ key: String = "q-1", type: TransactionType = .expense,
                        amount: Int64 = 3_500, destination: AccountID? = nil) async throws -> YuzhangDomain.Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: type,
            amount: Money(unchecked: amount, currency: .cny),
            accountID: account.id, destinationAccountID: destination,
            occurredAt: ref, source: .manual
        ))
    }

    // MARK: - C-47：未知交易类型不得静默当成"支出"

    func testUnknownTransactionTypeIsQuarantinedNotTreatedAsExpense() async throws {
        let tx = try await record()
        try await store.executeForTesting(
            "UPDATE transactions SET type = 'mystery' WHERE id = ?",
            [.text(tx.id.rawValue.uuidString)]
        )
        let transactions = try await store.fetchTransactions()
        XCTAssertTrue(transactions.isEmpty, "未知类型不能以任何类型身份进入统计")
        let report = await store.integrityReport()
        XCTAssertEqual(report.unknownTransactionTypes, 1, "必须分类上报，而不是静默当成 expense")
    }

    // MARK: - C-42：部分效应损坏 → 整条事件隔离

    func testEventWithPartiallyCorruptEffectsIsQuarantinedWholly() async throws {
        let second = try await store.createAccount(name: "储蓄", type: .bank, currency: .cny)
        let transfer = try await record("q-transfer", type: .transfer, amount: 5_000, destination: second.id)
        // 删掉一条效应：只剩"转出"或只剩"转入"
        try await store.executeForTesting(
            """
            DELETE FROM economic_effects WHERE id IN (
              SELECT id FROM economic_effects WHERE event_id IN (
                SELECT id FROM economic_events WHERE transaction_id = ?
              ) LIMIT 1
            )
            """,
            [.text(transfer.id.rawValue.uuidString)]
        )
        let events = try await store.fetchEvents()
        XCTAssertTrue(events.isEmpty, "少一边的转账效应不能参与重放（两个账户余额都会错）")
        let report = await store.integrityReport()
        XCTAssertEqual(report.eventsWithPartialEffects, 1)
    }

    // MARK: - A-12/A-22：元数据写入必须推进版本

    func testMetadataWritesAdvanceLedgerVersion() async throws {
        let tx = try await record()
        let category = try await store.ensureCategory(named: "测试分类")
        _ = try await store.createAccount(name: "第二账户", type: .bank, currency: .cny)

        func version() async throws -> Int64 { try await store.currentLedgerVersion() }

        func expectBump(_ label: String, _ mutate: () async throws -> Void) async throws {
            let before = try await version()
            try await mutate()
            let after = try await version()
            XCTAssertEqual(after, before + 1, label)
        }
        try await expectBump("改名是内容变化") { try await store.renameAccount(account.id, to: "新名字") }
        try await expectBump("默认账户变化是内容变化") { try await store.setDefaultAccount(account.id) }
        // 元数据（分类/备注）与报销状态**按既有契约不推进金融版本**（GapCloseTests.testR14）。
        // 这里显式钉住这个例外，避免以后被"顺手改成推进"——那会让账单重放签名/缓存语义变味。
        let beforeMeta = try await version()
        try await store.updateTransactionMetadata(tx.id, categoryID: category.id, note: "备注")
        try await store.setReimbursement(transactionID: tx.id, status: .pending)
        let afterMeta = try await version()
        XCTAssertEqual(afterMeta, beforeMeta, "描述性元数据不改变金融版本")

        try await expectBump("删分类会改写交易 → 内容变化") { try await store.deleteCategory(category.id) }
    }

    // MARK: - A-17：恢复不留"幽灵账"（交易在、事件不可用）

    func testRestoreDropsTransactionWhoseEventCannotBeUsable() async throws {
        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        let targetAccount = try await target.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        let tx = Transaction(
            accountID: targetAccount.id, type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny), occurredAt: ref, source: .manual
        )
        // 事件效应指向一个**不存在的账户** → 效应插入被外键拒绝 → 该交易没有可用事件
        let badEvent = EconomicEvent(
            transactionID: tx.id, type: .expense,
            effects: [EconomicEffect(
                accountID: AccountID(), direction: .decrease,
                amount: Money(unchecked: 3_500, currency: .cny)
            )],
            occurredAt: ref
        )

        let report = try await target.restoreBackup(
            accounts: [targetAccount], transactions: [tx], events: [badEvent]
        )
        XCTAssertEqual(report.transactionsInserted, 0, "没有可用事件的交易不能留在账本里")
        let stored = try await target.fetchTransactions()
        XCTAssertTrue(stored.isEmpty, "幽灵账（可见但永不进余额）必须被回滚")
        XCTAssertFalse(report.inconsistencies.isEmpty, "必须如实报告这次跳过")
    }
}

/// A-24：一致读——内容与版本必须来自同一次提交状态。
final class AtomicReadSnapshotTests: XCTestCase {
    func testReadSnapshotVersionMatchesContent() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        for index in 0..<3 {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("atomic-\(index)"), type: .expense,
                amount: Money(unchecked: 1_000, currency: .cny), accountID: account.id,
                occurredAt: Date(timeIntervalSince1970: 1_760_000_000), source: .manual
            ))
        }
        let snapshot = try await store.readLedgerSnapshot()
        XCTAssertEqual(snapshot.transactions.count, 3)
        XCTAssertEqual(snapshot.ledgerVersion, 3, "版本必须与内容对得上同一次提交")
        XCTAssertEqual(snapshot.accounts.count, 1)
        // 读事务结束后不能再留着锁：立刻写一笔必须成功
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("atomic-after"), type: .expense,
            amount: Money(unchecked: 500, currency: .cny), accountID: account.id,
            occurredAt: Date(timeIntervalSince1970: 1_760_000_100), source: .manual
        ))
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, 4)
    }
}

/// A-12/A-22：元数据变化必须让"分析"失效，但不能推进金融版本。
final class AnalysisVersionTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true
        )
    }

    private func record() async throws -> YuzhangDomain.Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("analysis-1"), type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny),
            accountID: (try await store.fetchAccounts()).first!.id,
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000), source: .manual
        ))
    }

    /// 改备注：金融版本不动、分析版本 +1。
    func testMetadataWriteBumpsAnalysisVersionOnly() async throws {
        let tx = try await record()
        let financialBefore = try await store.currentLedgerVersion()
        let analysisBefore = try await store.currentAnalysisVersion()

        try await store.updateTransactionMetadata(tx.id, categoryID: nil, note: "改个备注")

        let financialAfter = try await store.currentLedgerVersion()
        let analysisAfter = try await store.currentAnalysisVersion()
        XCTAssertEqual(financialAfter, financialBefore, "描述性元数据不推进金融版本（既有契约）")
        XCTAssertEqual(analysisAfter, analysisBefore + 1, "但分析版本必须推进，否则报表一直是旧的")
    }

    /// 记账：金融版本 +1；分析版本不动（金融版本的消费者已经会刷新）。
    func testFinancialWriteDoesNotBumpAnalysisVersion() async throws {
        let analysisBefore = try await store.currentAnalysisVersion()
        _ = try await record()
        let analysisAfter = try await store.currentAnalysisVersion()
        XCTAssertEqual(analysisAfter, analysisBefore)
    }

    /// 一致读同时带出两个版本，缓存键才不会漏。
    func testReadSnapshotCarriesAnalysisVersion() async throws {
        let tx = try await record()
        try await store.setReimbursement(transactionID: tx.id, status: .pending)
        let snapshot = try await store.readLedgerSnapshot()
        XCTAssertEqual(snapshot.analysisVersion, 1)
        XCTAssertEqual(snapshot.ledgerVersion, 1)
    }
}
