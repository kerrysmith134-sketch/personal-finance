import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 32 轮 TDD：**导出必须是同一版账本的快照**。
///
/// 缺陷来源：`exportBackup` 分三次抓取（账户 / 交易 / 事件），中间可能有写入落库，
/// 于是备份里会出现"事件指向一笔不在备份里的交易"——这种撕裂的备份恢复后
/// 余额与事实不符，而用户拿到文件时毫无察觉（备份里连账本版本都没有，事后也无从判断）。
final class BackupSnapshotConsistencyTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeTransaction(_ id: TransactionID = TransactionID(), minor: Int64 = 3_500) -> Transaction {
        Transaction(id: id, accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: minor, currency: cny),
                    occurredAt: ref, source: .manual)
    }

    /// 自洽的数据：没有问题。
    func testConsistentSnapshotHasNoProblems() {
        let tx = makeTransaction()
        let account = Account(name: "现金", type: .cash, currency: cny)
        let aligned = Transaction(
            id: tx.id, accountID: account.id, type: tx.type, amount: tx.amount,
            occurredAt: tx.occurredAt, source: tx.source
        )
        let event = EconomicEvent(
            transactionID: tx.id, type: .expense,
            effects: [EconomicEffect(accountID: account.id, direction: .decrease, amount: tx.amount)],
            occurredAt: ref
        )
        XCTAssertTrue(LedgerExporter.validateBackup(accounts: [account], transactions: [aligned], events: [event]).isEmpty)
    }

    /// **撕裂的备份**（事件在、交易不在）：必须被查出来，而不是照写不误。
    func testEventWithoutTransactionIsDetected() {
        let account = Account(name: "现金", type: .cash, currency: cny)
        let tx = makeTransaction()
        let event = EconomicEvent(
            transactionID: tx.id, type: .expense,
            effects: [EconomicEffect(accountID: account.id, direction: .decrease, amount: tx.amount)],
            occurredAt: ref
        )
        // 交易没被包含进来（典型：抓取交易之后又记了一笔）
        let problems = LedgerExporter.validateBackup(accounts: [account], transactions: [], events: [event])
        XCTAssertFalse(problems.isEmpty, "事件指向的交易不在备份里，必须报出来")
        XCTAssertTrue(problems.contains { $0.contains("不在备份里") }, problems.joined(separator: "；"))
    }

    /// 反向撕裂（交易在、事件不在）：余额无法重放，同样要报。
    func testTransactionWithoutEventIsDetected() {
        let account = Account(name: "现金", type: .cash, currency: cny)
        let tx = makeTransaction()
        let problems = LedgerExporter.validateBackup(accounts: [account], transactions: [tx], events: [])
        XCTAssertFalse(problems.isEmpty)
        XCTAssertTrue(problems.contains { $0.contains("没有对应的余额事件") }, problems.joined(separator: "；"))
    }

    /// 引用不存在的账户也要报（恢复后效应落不到任何账户）。
    func testEventReferencingUnknownAccountIsDetected() {
        let tx = makeTransaction()
        let event = EconomicEvent(
            transactionID: tx.id, type: .expense,
            effects: [EconomicEffect(accountID: AccountID(), direction: .decrease, amount: tx.amount)],
            occurredAt: ref
        )
        let problems = LedgerExporter.validateBackup(accounts: [], transactions: [tx], events: [event])
        XCTAssertTrue(problems.contains { $0.contains("账户") }, problems.joined(separator: "；"))
    }

    /// 备份要带上账本版本（事后能回答"这份备份是哪一版"，撕裂也能自查）。
    func testBackupCarriesLedgerVersion() throws {
        let tx = makeTransaction()
        let data = try LedgerExporter.jsonBackup(
            accounts: [], transactions: [tx], events: [], exportedAt: ref, ledgerVersion: 42
        )
        let backup = try LedgerExporter.decodeBackup(data)
        XCTAssertEqual(backup.schemaVersion, 3)
        XCTAssertEqual(backup.ledgerVersion, 42)

        // 不传版本时是 nil（老调用方行为不变），且不影响解码
        let bare = try LedgerExporter.jsonBackup(accounts: [], transactions: [tx], events: [], exportedAt: ref)
        XCTAssertNil(try LedgerExporter.decodeBackup(bare).ledgerVersion)
    }

    /// 旧备份（没有 ledgerVersion 字段）仍要能解码——换机的人手里正是旧文件。
    func testOldBackupWithoutLedgerVersionStillDecodes() throws {
        let json = """
        {"schemaVersion":2,"exportedAt":"2026-10-01T00:00:00Z","accounts":[],"transactions":[],"events":[]}
        """
        let backup = try LedgerExporter.decodeBackup(Data(json.utf8))
        XCTAssertEqual(backup.schemaVersion, 2)
        XCTAssertNil(backup.ledgerVersion)
        XCTAssertNil(backup.categoryNames)
    }
}
