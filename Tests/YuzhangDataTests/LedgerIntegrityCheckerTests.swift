import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// C-40：终局一致性校验——写入期不变量管不到的"跨行不一致"必须能被发现。
final class LedgerIntegrityCheckerTests: XCTestCase {
    private var store: LedgerStore!
    private var account: Account!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true
        )
    }

    private func record(_ key: String = "int-1", type: TransactionType = .expense,
                        destination: AccountID? = nil) async throws -> YuzhangDomain.Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: type,
            amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account.id, destinationAccountID: destination,
            occurredAt: ref, source: .manual
        ))
    }

    func testCleanLedgerHasNoIssues() async throws {
        _ = try await record()
        let report = try await store.checkIntegrity()
        XCTAssertTrue(report.isClean, "干净账本不该报任何问题：\(report.issues)")
        XCTAssertNil(report.summary)
        XCTAssertEqual(report.ledgerVersion, 1)
    }

    /// 交易还在、效应被删 → 幽灵账（界面看得见、余额里没有）。
    func testTransactionWithoutUsableEffectsIsReported() async throws {
        let tx = try await record()
        try await store.executeForTesting(
            "DELETE FROM economic_effects WHERE event_id IN (SELECT id FROM economic_events WHERE transaction_id = ?)",
            [.text(tx.id.rawValue.uuidString)]
        )
        let report = try await store.checkIntegrity()
        XCTAssertTrue(report.issues.contains { $0.kind == .ghostTransaction }, "\(report.issues)")
        XCTAssertNotNil(report.summary)
    }

    /// 转账只剩一条效应 → 形状非法。
    func testTransferWithSingleEffectIsReported() async throws {
        let second = try await store.createAccount(name: "储蓄", type: .bank, currency: .cny)
        let transfer = try await record("int-transfer", type: .transfer, destination: second.id)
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
        let report = try await store.checkIntegrity()
        XCTAssertTrue(report.issues.contains { $0.kind == .transferShapeInvalid }, "\(report.issues)")
    }

    /// 已冲销交易仍挂着有效事件（重放会把已冲销的钱再算一遍）。
    func testActiveEventOnReversedTransactionIsReported() async throws {
        let tx = try await record()
        try await store.executeForTesting(
            "UPDATE transactions SET financial_status = 'reversed' WHERE id = ?",
            [.text(tx.id.rawValue.uuidString)]
        )
        let report = try await store.checkIntegrity()
        XCTAssertTrue(report.issues.contains { $0.kind == .voidStateMismatch }, "\(report.issues)")
    }

    /// 有效交易的事件全被作废 → 同样是不一致。
    func testVoidedEventsOnActiveTransactionIsReported() async throws {
        let tx = try await record()
        try await store.executeForTesting(
            "UPDATE economic_events SET voided = 1 WHERE transaction_id = ?",
            [.text(tx.id.rawValue.uuidString)]
        )
        let report = try await store.checkIntegrity()
        XCTAssertTrue(report.issues.contains { $0.kind == .voidStateMismatch }, "\(report.issues)")
    }

    /// 悬空关系链（指向不存在的交易）。
    func testDanglingRelationIsReported() async throws {
        try await store.executeForTesting(
            "INSERT INTO transaction_relations (id,from_transaction_id,to_transaction_id,relation_type,reason,created_at) VALUES (?,?,?,?,?,?)",
            [.text(UUID().uuidString), .text(UUID().uuidString), .text(UUID().uuidString),
             .text("reversal"), .null, .text("2026-10-01T00:00:00.000Z")]
        )
        let report = try await store.checkIntegrity()
        XCTAssertTrue(report.issues.contains { $0.kind == .danglingRelation }, "\(report.issues)")
    }

    /// 效应指向不存在的账户（SQLite FK 关闭时外部改库的结果）。
    func testEffectWithMissingAccountIsReported() async throws {
        let tx = try await record()
        try await store.executeForTesting("PRAGMA foreign_keys=OFF")
        try await store.executeForTesting(
            "UPDATE economic_effects SET account_id = ? WHERE event_id IN (SELECT id FROM economic_events WHERE transaction_id = ?)",
            [.text(UUID().uuidString), .text(tx.id.rawValue.uuidString)]
        )
        try await store.executeForTesting("PRAGMA foreign_keys=ON")
        let report = try await store.checkIntegrity()
        XCTAssertTrue(report.issues.contains { $0.kind == .effectWithoutAccount }, "\(report.issues)")
    }
}

/// C-51：版本推进的上限与"元数据缺失不伪装 0"。
final class LedgerVersionBoundsTests: XCTestCase {
    func testMissingMetadataRowIsAnErrorNotVersionZero() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.executeForTesting("DELETE FROM ledger_metadata WHERE id = 1")
        do {
            _ = try await store.currentLedgerVersion()
            XCTFail("元数据缺失必须报错，而不是伪装成版本 0")
        } catch let error as LedgerError {
            guard case .invariantViolation = error else {
                return XCTFail("期望 invariantViolation，实际 \(error)")
            }
        }
    }

    func testVersionAtUpperBoundStopsAdvancing() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        try await store.executeForTesting(
            "UPDATE ledger_metadata SET current_version = ? WHERE id = 1", [.int(Int64.max)]
        )
        do {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("max-version"), type: .expense,
                amount: Money(unchecked: 100, currency: .cny), accountID: account.id,
                occurredAt: Date(), source: .manual
            ))
            XCTFail("版本已达上限时必须拒绝推进（否则回绕成负数）")
        } catch let error as LedgerError {
            guard case .invariantViolation = error else {
                return XCTFail("期望 invariantViolation，实际 \(error)")
            }
        }
        // 失败必须整笔回滚
        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 0)
    }
}

/// C-44：自检结果必须能被持久化——重启后还能回答"上次自检发现了什么"。
final class IntegrityReportPersistenceTests: XCTestCase {
    func testSavedReportSurvivesNewInstance() async throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-integrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        let dbPath = path.appendingPathComponent("yuzhang.sqlite").path

        let first = try LedgerStore(path: dbPath)
        try await first.seedDefaultCategories()
        let account = try await first.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        let tx = try await first.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("persist-1"), type: .expense,
            amount: Money(unchecked: 100, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .manual
        ))
        // 制造一个问题
        try await first.executeForTesting(
            "DELETE FROM economic_effects WHERE event_id IN (SELECT id FROM economic_events WHERE transaction_id = ?)",
            [.text(tx.id.rawValue.uuidString)]
        )
        let report = try await first.checkIntegrity()
        XCTAssertFalse(report.isClean)
        try await first.saveIntegrityReport(report)

        // 模拟重启：新实例读同一份库
        let second = try LedgerStore(path: dbPath)
        let restored = try await second.lastIntegrityReport()
        let unwrapped = try XCTUnwrap(restored)
        XCTAssertEqual(unwrapped.ledgerVersion, report.ledgerVersion)
        XCTAssertEqual(unwrapped.issues.count, report.issues.count)
        XCTAssertTrue(unwrapped.issues.contains { $0.kind == .ghostTransaction })

        try? FileManager.default.removeItem(at: path)
    }
}
