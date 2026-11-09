import XCTest
import Foundation
import YuzhangFinance
import YuzhangShared
import YuzhangDomain
@testable import YuzhangData

/// 轮 17–20：**幂等与状态机的边角**（记账重试 / 导入批次 / 空账本）。
final class IdempotencyAndStateMachineTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        return (store, account.id)
    }

    private func command(_ account: AccountID, key: String, minor: Int64) -> LedgerRecordCommand {
        LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(key), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        )
    }

    // MARK: - 轮 17：导入批次状态机

    func testImportBatchLifecycleRunsToCompletedWithCounters() async throws {
        let (store, _) = try await makeStore()
        var batch = try await store.beginImportBatch(sourceKind: "alipay", startedAt: ref)
        let running = try await store.fetchImportBatches(limit: 5)
        XCTAssertEqual(running.first?.status, .running, "开始后必须是 running（进程被杀时启动流程据此收尾）")
        XCTAssertNil(running.first?.finishedAt)

        batch.finishedAt = ref.addingTimeInterval(60)
        batch.totalRows = 10
        batch.imported = 7
        batch.duplicatesSkipped = 2
        batch.failedCount = 1
        batch.status = .completed
        try await store.finishImportBatch(batch)

        let done = try await store.fetchImportBatches(limit: 5).first
        XCTAssertEqual(done?.status, .completed)
        XCTAssertEqual(done?.imported, 7)
        XCTAssertEqual(done?.duplicatesSkipped, 2)
        XCTAssertEqual(done?.failedCount, 1)
        XCTAssertNotNil(done?.finishedAt)
    }

    /// 卡在 running 的旧批次（进程被杀）必须能被收尾成 failed——否则界面上永远"导入中"。
    func testStaleRunningBatchIsAbandonedAsFailed() async throws {
        let (store, _) = try await makeStore()
        _ = try await store.beginImportBatch(sourceKind: "wechat", startedAt: ref.addingTimeInterval(-3_600))
        let abandoned = try await store.abandonStaleImportBatches(olderThan: 300)
        XCTAssertEqual(abandoned, 1)

        let batches = try await store.fetchImportBatches(limit: 5)
        XCTAssertEqual(batches.first?.status, .failed, "收尾后不能停在 running")
        XCTAssertNotNil(batches.first?.finishedAt)
    }

    // MARK: - 轮 18：幂等键语义

    func testSameKeySameContentIsIdempotent() async throws {
        let (store, account) = try await makeStore()
        let first = try await store.record(command(account, key: "same-key", minor: 3_500))
        let second = try await store.record(command(account, key: "same-key", minor: 3_500))
        XCTAssertEqual(first.id, second.id, "同键同内容 → 返回原记录，不新建")
        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 1, "账本里只能有一笔")
    }

    func testSameKeyDifferentContentIsRejected() async throws {
        let (store, account) = try await makeStore()
        _ = try await store.record(command(account, key: "conflict-key", minor: 3_500))
        do {
            _ = try await store.record(command(account, key: "conflict-key", minor: 9_900))
            XCTFail("同键不同内容必须拒绝")
        } catch let error as LedgerError {
            guard case .idempotencyConflict = error else {
                return XCTFail("期望 idempotencyConflict，实际 \(error)")
            }
        }
        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 1, "冲突不得落第二笔")
    }

    // MARK: - 轮 19：冲销后用同一幂等键重试

    /// store 层语义：幂等键命中的记录已作废时，**不能**当成本次成功返回
    /// （旧实现直接把 reversed 行返回 → 用户以为记上了，账本其实没动）。
    func testVoidedIdempotencyHitIsRejectedNotReturnedAsSuccess() async throws {
        let (store, account) = try await makeStore()
        let first = try await store.record(command(account, key: "retry-key", minor: 3_500))
        _ = try await store.correct(transactionID: first.id, mode: .reverse, reason: "记错了")

        do {
            _ = try await store.record(command(account, key: "retry-key", minor: 3_500))
            XCTFail("作废行不能当成功返回")
        } catch let error as LedgerError {
            guard case .idempotencyHitVoidedRecord(let id) = error else {
                return XCTFail("期望 idempotencyHitVoidedRecord，实际 \(error)")
            }
            XCTAssertEqual(id, first.id)
        }
    }

    /// 管线层：冲销后**重说同一句话**要能记上（用确定性后缀键自动重试一次），
    /// 且再确认一次命中的是那一笔新记录（幂等不破）。
    func testPipelineRecordsAgainAfterReversalAndStaysIdempotent() async throws {
        let (store, account) = try await makeStore()
        _ = account
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let draft = try await pipeline.draft(from: "咖啡 35")
        let first = try await pipeline.confirm(draft, rawInput: "咖啡 35", source: .text)
        _ = try await store.correct(transactionID: first.id, mode: .reverse, reason: "记错了")

        let again = try await pipeline.confirm(
            try await pipeline.draft(from: "咖啡 35"), rawInput: "咖啡 35", source: .text
        )
        XCTAssertNotEqual(again.id, first.id, "冲销后重记必须是新记录")
        XCTAssertEqual(again.financialStatus, .active)

        let third = try await pipeline.confirm(
            try await pipeline.draft(from: "咖啡 35"), rawInput: "咖啡 35", source: .text
        )
        XCTAssertEqual(third.id, again.id, "相同重记第二次应幂等命中同一笔（不重复记账）")
        let active = try await store.fetchTransactions().filter { $0.financialStatus == .active }
        XCTAssertEqual(active.count, 1)
    }

    // MARK: - 轮 20：空账本边界

    func testEmptyLedgerEnginesReturnSaneValues() async throws {
        let (store, _) = try await makeStore()
        let txs = try await store.fetchTransactions()
        let period = DateInterval(start: ref, duration: 86_400)
        let flow = CashflowEngine.cashflow(transactions: txs, period: period, currency: .cny)
        XCTAssertEqual(flow.incomeMinor, 0)
        XCTAssertEqual(flow.expenseMinor, 0)
        XCTAssertEqual(flow.netMinor, 0)
        let categories = try await store.fetchCategories()
        XCTAssertTrue(SpendingEngine.byCategory(
            transactions: txs, categories: categories,
            period: period, currency: .cny
        ).isEmpty)
        XCTAssertTrue(BudgetEngine.statuses(
            transactions: txs, categories: categories,
            budgets: [], reference: ref, currency: .cny, calendar: Calendar(identifier: .gregorian)
        ).isEmpty)
    }
}
