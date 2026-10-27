import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// 阶段 A（账本原子性）的回归测试。
///
/// 审计结论（docs/reviews/REVIEW… 与 ChatGPT 审计收敛方案）指出的核心风险是：
/// **关键写入只要有一行"安静地没写成"，账本就会以看起来完整的样子提交。**
/// 所以这里的测试不是"正常路径能跑通"，而是**注入故障**，证明整笔会回滚：
///   · 冲销关系链写失败 → 交易状态必须仍是 active；
///   · 版本推进影响 0 行 → 交易行不能留下；
///   · 同键不同内容 → 必须报冲突而不是返回旧交易。
final class LedgerAtomicityTests: XCTestCase {
    private var store: LedgerStore!
    private var account: Account!

    private let baseTime = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        account = try await store.ensureAccount(name: "现金", type: .cash, currency: .cny)
    }

    private func command(
        amount: Int64 = 3_500,
        key: String = "atomic-1",
        occurredAt: Date? = nil
    ) -> LedgerRecordCommand {
        LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key),
            type: .expense,
            amount: Money(unchecked: amount, currency: .cny),
            accountID: account.id,
            occurredAt: occurredAt ?? baseTime,
            note: "测试",
            source: .manual
        )
    }

    // MARK: - 版本推进必须"真的推进"

    /// 版本推进影响 0 行时（`RAISE(IGNORE)` 精确模拟这种"不报错的失败"），
    /// 整笔记账必须回滚——否则后续会用旧版本当新版本。
    func testVersionAdvanceFailureRollsBackWholeRecord() async throws {
        try await store.executeForTesting("""
        CREATE TRIGGER ignore_version BEFORE UPDATE ON ledger_metadata
        BEGIN SELECT RAISE(IGNORE); END;
        """)

        do {
            _ = try await store.record(command())
            XCTFail("版本没推进却提交成功——这正是要防的漏洞")
        } catch let error as LedgerError {
            guard case .invariantViolation(let detail) = error else {
                return XCTFail("期望 invariantViolation，实际 \(error)")
            }
            XCTAssertTrue(detail.contains("版本"), "错误应指明版本问题：\(detail)")
        }

        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 0, "回滚后不能留下交易行")
    }

    // MARK: - 冲销关系链必须在事务内

    /// 关系链 INSERT 失败时，整笔冲销必须回滚：
    /// 交易仍是 active、版本不变。此前关系链在 COMMIT 之后写，
    /// 这边失败那边已经提交——留下"已冲销、无关系链"的半成品。
    func testReverseRollsBackWhenRelationInsertFails() async throws {
        let tx = try await store.record(command())
        let versionBefore = try await store.currentLedgerVersion()

        try await store.executeForTesting("""
        CREATE TRIGGER fail_relation BEFORE INSERT ON transaction_relations
        BEGIN SELECT RAISE(ABORT, 'injected'); END;
        """)

        do {
            _ = try await store.correct(transactionID: tx.id, mode: .reverse, reason: "注入失败")
            XCTFail("关系链写失败必须让整笔冲销失败")
        } catch {
            // 期望：注入的 ABORT 冒泡出来
        }

        let reloaded = try await store.fetchTransaction(tx.id)
        XCTAssertEqual(reloaded?.financialStatus, .active, "冲销失败必须回滚状态")
        let versionAfter = try await store.currentLedgerVersion()
        XCTAssertEqual(versionAfter, versionBefore, "冲销失败不能推进版本")

        let liveEventRows = try await store.rowsForTesting(
            "SELECT COUNT(*) AS v FROM economic_events WHERE transaction_id = ? AND voided = 0",
            [.text(tx.id.rawValue.uuidString)]
        )
        let liveEvents = liveEventRows.first?["v"]?.int ?? 0
        XCTAssertEqual(liveEvents, 1, "冲销失败后事件必须仍然有效")
    }

    func testReverseWritesRelationInsideTransactionAndAdvancesVersion() async throws {
        let tx = try await store.record(command())
        let versionBefore = try await store.currentLedgerVersion()

        let outcome = try await store.correct(transactionID: tx.id, mode: .reverse, reason: "记错了")

        XCTAssertEqual(outcome.newLedgerVersion, versionBefore + 1)
        let reloaded = try await store.fetchTransaction(tx.id)
        XCTAssertEqual(reloaded?.financialStatus, .reversed)
        let relationRows = try await store.rowsForTesting(
            "SELECT COUNT(*) AS v FROM transaction_relations WHERE from_transaction_id = ?",
            [.text(tx.id.rawValue.uuidString)]
        )
        let relations = relationRows.first?["v"]?.int ?? 0
        XCTAssertEqual(relations, 1, "冲销必须留下且只留下一条关系链")
    }

    // MARK: - 幂等：重试 vs 冲突

    func testSameKeySameContentReturnsOriginalWithoutNewRow() async throws {
        let first = try await store.record(command())
        let second = try await store.record(command())

        XCTAssertEqual(first.id, second.id, "同键同内容应命中幂等")
        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 1, "重试不能多记一笔")
    }

    /// 同键**不同内容**是"用户改了金额又点了一次"，不是重试。
    /// 若当成重试返回旧交易，第二笔会被静默吞掉（账对不上且用户不知情）。
    func testSameKeyDifferentContentThrowsConflict() async throws {
        _ = try await store.record(command(amount: 3_500, key: "conflict"))
        do {
            _ = try await store.record(command(amount: 9_900, key: "conflict"))
            XCTFail("同键不同金额必须报冲突")
        } catch let error as LedgerError {
            guard case .idempotencyConflict = error else {
                return XCTFail("期望 idempotencyConflict，实际 \(error)")
            }
        }
        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 1, "冲突时不能写入第二笔")
    }

    // MARK: - 编辑更正（amend）

    func testAmendIsIdempotentForSameContent() async throws {
        let original = try await store.record(command(amount: 3_500))
        let amendment = TransactionAmendment(
            type: .expense,
            amountMinor: 4_800,
            currency: .cny,
            accountID: account.id,
            occurredAt: baseTime,
            note: "改了金额"
        )

        let first = try await store.amend(transactionID: original.id, to: amendment, reason: "金额记错")
        let second = try await store.amend(transactionID: original.id, to: amendment, reason: "金额记错")

        XCTAssertEqual(first.id, second.id, "同一次编辑的重试必须回到同一笔替换交易")
        let active = try await store.fetchTransactions().filter { $0.financialStatus == .active }
        XCTAssertEqual(active.count, 1, "不能因为重试留下两笔有效记录")
        XCTAssertEqual(active.first?.amount.minorUnits, 4_800)
    }

    func testAmendAdvancesVersionAndWritesRelationAndVoidsOriginal() async throws {
        let original = try await store.record(command(amount: 3_500))
        let versionBefore = try await store.currentLedgerVersion()

        let replacement = try await store.amend(
            transactionID: original.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 4_200, currency: .cny,
                accountID: account.id, occurredAt: baseTime
            ),
            reason: "改金额"
        )

        let versionAfter = try await store.currentLedgerVersion()
        XCTAssertEqual(versionAfter, versionBefore + 1, "编辑必须推进版本")
        let originalAfter = try await store.fetchTransaction(original.id)
        XCTAssertEqual(originalAfter?.financialStatus, .reversed, "原记录必须冲销")

        let editRelationRows = try await store.rowsForTesting(
            "SELECT COUNT(*) AS v FROM transaction_relations WHERE from_transaction_id = ? AND to_transaction_id = ?",
            [.text(original.id.rawValue.uuidString), .text(replacement.id.rawValue.uuidString)]
        )
        let relations = editRelationRows.first?["v"]?.int ?? 0
        XCTAssertEqual(relations, 1, "编辑必须留下原→新的关系链")

        let liveOriginalRows = try await store.rowsForTesting(
            "SELECT COUNT(*) AS v FROM economic_events WHERE transaction_id = ? AND voided = 0",
            [.text(original.id.rawValue.uuidString)]
        )
        let liveOriginalEvents = liveOriginalRows.first?["v"]?.int ?? 0
        XCTAssertEqual(liveOriginalEvents, 0, "原记录的事件必须作废")
    }
}
