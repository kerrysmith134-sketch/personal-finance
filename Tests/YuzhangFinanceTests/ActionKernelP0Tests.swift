import XCTest
import YuzhangDomain
import YuzhangData
import YuzhangFinance

/// 外部审计（2026-12-31）Action Kernel P0 集群：执行恢复 / 原子性 / 撤销数据。
///
/// 审计三条声明全部对当前代码核实**成立**：
/// B) verify 失败 → 信封 .failed 且 undoJSON 从未落库（只在 .verified 时写入）——
///    副作用可能已生效却连撤销数据一起丢；且 undo 守卫只认 .verified，
///    "结果未知"的动作连对账通道都被状态机关死。
/// C) 批量改分类的半失败回滚传 `note: nil` → 已改交易的备注被清空（真数据完整性缺陷）。
/// D) 批量逐笔提交非原子，回滚本身可能失败且被 try? 吞掉。
final class ActionKernelP0Tests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private func makeFixture() async throws -> (
        store: LedgerStore, account: AccountID, category: CategoryRecord,
        runner: ActionEnvelopeRunner
    ) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let category = try await store.createCategory(name: "测试编排", kind: .expense)
        let registry = ActionExecutorRegistry(executors: [
            BudgetAdjustExecutor(budgets: store, categories: store),
            BatchCategorizeExecutor(ledger: store, metadata: store),
            GoalCreateExecutor(goals: store, deleting: store),
        ])
        return (store, account.id, category, ActionEnvelopeRunner(store: store, registry: registry))
    }

    private func batchEnvelope(transactionIDs: [String], category: CategoryRecord) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: .categorizeBatch,
            intent: "把 \(transactionIDs.count) 笔改成「\(category.name)」",
            evidence: [EvidenceRef(kind: .fact, id: "fact-1", label: "学习映射命中")],
            impact: ActionImpact(affectedCount: transactionIDs.count, amountMinorDelta: 0, summary: "批量归类"),
            previewText: "批量改分类",
            autonomyLevel: "confirm",
            payloadJSON: """
            {"transactionIDs":\(transactionIDs),"categoryID":"\(category.id.rawValue.uuidString)"}
            """,
            idempotencyKey: "runner-batch-\(transactionIDs.hashValue)",
            at: now
        )
    }

    /// 经真实存储入账一笔支出（带备注），走 record 命令（幂等/事件同链路）。
    private func makeTransaction(
        _ store: LedgerStore, account: AccountID, name: String,
        note: String? = nil, at daysAgo: Int = 1
    ) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            id: TransactionID(),
            idempotencyKey: IdempotencyKey("p0:\(name):\(daysAgo)"),
            type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account,
            occurredAt: Date().addingTimeInterval(-Double(daysAgo) * 86_400),
            note: note, source: .manual
        ))
    }

    // MARK: - 审计 B：verify 异常 = 结果未知，撤销数据必须保留且可达

    /// verify 抛错（基础设施抖动）→ 信封进入**待核对**（不是失败）且**撤销数据保留**，
    /// 原因说"结果未知"，撤销可以从待核对恢复执行前状态。
    /// （状态语义见 ActionReconciliationTests：本轮起"结果未知"= .needsReview。）
    func testVerifyThrowKeepsUndoDataAndAllowsUndo() async throws {
        let (store, account, category, runner) = try await makeFixture()
        let transaction = try await makeTransaction(store, account: account, name: "午饭", note: "和同事一起")
        let proposed = try await runner.propose(
            try batchEnvelope(transactionIDs: [transaction.id.rawValue.uuidString], category: category)
        )
        _ = try await runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(10))

        // 让 verify 抛错：换一个 verify 永远抛错的注册表包装
        let throwingVerify = ThrowingVerifyExecutor(
            inner: BatchCategorizeExecutor(ledger: store, metadata: store),
            capability: .categorizeBatch
        )
        let brokenRunner = ActionEnvelopeRunner(
            store: store, registry: ActionExecutorRegistry(executors: [throwingVerify])
        )
        let step = try await brokenRunner.executeAuthorized(id: proposed.envelope.id, at: now.addingTimeInterval(11))
        XCTAssertEqual(step.envelope.state, .needsReview)
        XCTAssertNotNil(step.envelope.undoJSON, "执行已生效——撤销数据必须保留（审计 B）")
        XCTAssertTrue(step.envelope.failureReason?.contains("结果未知") == true,
                      "失败原因要如实说'结果未知'：\(step.envelope.failureReason ?? "")")

        // 撤销可以从待核对恢复执行前状态（对账通道不再被状态机关死）
        let undone = try await runner.undo(id: proposed.envelope.id, at: now.addingTimeInterval(20))
        XCTAssertEqual(undone.envelope.state, .revoked)
        let restored = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(restored?.categoryID, nil, "回到执行前：原本未分类")
        XCTAssertEqual(restored?.note, "和同事一起", "备注不能被撤销路径清掉")
    }

    /// verify 返回 .failed（读回不一致，如半生效）→ 同样保留撤销数据，允许对账撤销。
    func testVerifyMismatchKeepsUndoToo() async throws {
        let (store, account, category, runner) = try await makeFixture()
        let transaction = try await makeTransaction(store, account: account, name: "打车", note: nil)
        let proposed = try await runner.propose(
            try batchEnvelope(transactionIDs: [transaction.id.rawValue.uuidString], category: category)
        )
        _ = try await runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(10))
        let mismatchVerify = MismatchVerifyExecutor(
            inner: BatchCategorizeExecutor(ledger: store, metadata: store),
            capability: .categorizeBatch
        )
        let brokenRunner = ActionEnvelopeRunner(
            store: store, registry: ActionExecutorRegistry(executors: [mismatchVerify])
        )
        let step = try await brokenRunner.executeAuthorized(id: proposed.envelope.id, at: now.addingTimeInterval(11))
        XCTAssertEqual(step.envelope.state, .needsReview)
        XCTAssertNotNil(step.envelope.undoJSON, "半生效状态更需要可回退")
        let undone = try await runner.undo(id: proposed.envelope.id, at: now.addingTimeInterval(20))
        XCTAssertEqual(undone.envelope.state, .revoked)
    }

    // MARK: - 审计 B：进程被杀后 .executing 恢复

    /// 崩溃恢复：executing 态的信封带撤销数据 → 进入待核对（结果未知但可撤销）；
    /// 不带 → 进入待核对且如实说"无撤销数据，请手动核对"。verified 的信封不受影响。
    func testSweepRecoversStaleExecutingEnvelopes() async throws {
        let (store, account, category, runner) = try await makeFixture()
        let t1 = try await makeTransaction(store, account: account, name: "第一笔", note: nil)
        let t2 = try await makeTransaction(store, account: account, name: "第二笔", note: nil)

        // A：模拟"执行生效后、verify 前进程被杀"——executing + undoJSON 已附加
        let envelopeA = try await runner.propose(
            try batchEnvelope(transactionIDs: [t1.id.rawValue.uuidString], category: category)
        ).envelope
        _ = try await runner.authorize(id: envelopeA.id, at: now.addingTimeInterval(10))
        _ = try await store.transitionActionEnvelope(
            id: envelopeA.id, to: .executing, at: now.addingTimeInterval(11), actor: "runtime"
        )
        try await store.attachActionEnvelopeUndoJSON(
            id: envelopeA.id,
            undoJSON: "{\"entries\":[{\"transactionID\":\"\(t1.id.rawValue.uuidString)\",\"previousCategoryID\":null}]}",
            at: now.addingTimeInterval(12)
        )

        // B：模拟"执行前/中被打断"——executing 且无撤销数据
        let envelopeB = try await runner.propose(
            try batchEnvelope(transactionIDs: [t2.id.rawValue.uuidString], category: category)
        ).envelope
        _ = try await runner.authorize(id: envelopeB.id, at: now.addingTimeInterval(10))
        _ = try await store.transitionActionEnvelope(
            id: envelopeB.id, to: .executing, at: now.addingTimeInterval(11), actor: "runtime"
        )

        let recovered = try await store.sweepStaleExecutingActionEnvelopes(
            now: now.addingTimeInterval(600), actor: "runtime"
        )
        XCTAssertEqual(recovered, 2)

        let a = try await store.fetchActionEnvelope(id: envelopeA.id)
        XCTAssertEqual(a?.state, .needsReview, "中断 ≠ 失败：明确进入对账")
        XCTAssertTrue(a?.failureReason?.contains("可尝试撤销") == true, a?.failureReason ?? "")
        XCTAssertNotNil(a?.undoJSON, "可撤销路径的撤销数据必须保留")

        let b = try await store.fetchActionEnvelope(id: envelopeB.id)
        XCTAssertEqual(b?.state, .needsReview)
        XCTAssertTrue(b?.failureReason?.contains("手动核对") == true, b?.failureReason ?? "")

        // 恢复后 A 仍然可以撤销（对账通道）
        let undone = try await runner.undo(id: envelopeA.id, at: now.addingTimeInterval(700))
        XCTAssertEqual(undone.envelope.state, .revoked)
        let restored = try await store.fetchTransaction(t1.id)
        XCTAssertEqual(restored?.categoryID, nil)
    }

    // MARK: - 审计 C/D：批量改分类的原子性

    /// 批量改分类走**单次批量端口调用**（单事务、原子）：端口失败 → 一笔都不改，
    /// 且不存在"回滚写"（旧实现逐笔改 + 逐笔回滚 + try? 吞错，备注被 note:nil 清空）。
    func testBatchIsAtomicAndNeverRollsBackWithNoteLoss() async throws {
        let (store, account, category, _) = try await makeFixture()
        let t1 = try await makeTransaction(store, account: account, name: "第一笔", note: "备注一")
        let t2 = try await makeTransaction(store, account: account, name: "第二笔", note: "备注二")

        let recording = RecordingMetadata()   // 成功路径：记录调用形态
        let executor = BatchCategorizeExecutor(ledger: store, metadata: recording)
        let payload = """
        {"transactionIDs":["\(t1.id.rawValue.uuidString)","\(t2.id.rawValue.uuidString)"],"categoryID":"\(category.id.rawValue.uuidString)"}
        """
        _ = try await executor.execute(payloadJSON: payload, envelopeID: ActionEnvelopeID())
        XCTAssertEqual(recording.batchCalls.count, 1, "必须一次批量调用（原子），不是逐笔")
        XCTAssertEqual(recording.batchCalls.first?.map(\.id.rawValue.uuidString),
                       [t1.id.rawValue.uuidString, t2.id.rawValue.uuidString])
        XCTAssertEqual(recording.batchCalls.first?.map(\.note), ["备注一", "备注二"],
                       "批量调用必须携带原备注（审计 C：note:nil 会清空备注）")

        // 失败路径：批量端口抛错 → 整体失败，账本零改动（原子）
        let failing = ThrowingBatchMetadata()
        let failingExecutor = BatchCategorizeExecutor(ledger: store, metadata: failing)
        do {
            _ = try await failingExecutor.execute(payloadJSON: payload, envelopeID: ActionEnvelopeID())
            XCTFail("端口抛错必须向上传播")
        } catch {
            XCTAssertEqual(failing.batchCalls, 1, "只调一次批量，没有逐笔重试/回滚写")
        }
        let unchanged1 = try await store.fetchTransaction(t1.id)
        let unchanged2 = try await store.fetchTransaction(t2.id)
        XCTAssertEqual(unchanged1?.categoryID, nil, "原子失败：第一笔分类不动")
        XCTAssertEqual(unchanged1?.note, "备注一", "原子失败：第一笔备注不动")
        XCTAssertEqual(unchanged2?.categoryID, nil)
        XCTAssertEqual(unchanged2?.note, "备注二")
    }

    // MARK: - 审计 B：undo 守卫

    /// `.failed` 是真正的失败（执行没生效）——没有东西可撤销，守卫要明确拒绝；
    /// "结果未知但可能已生效"的信封在 `.needsReview`，由 ActionReconciliationTests 覆盖。
    private func budgetEnvelope(category: CategoryRecord, minor: Int64 = 150_000) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: .budgetAdjust,
            intent: "把测试分类预算调到 \(minor) 分",
            evidence: [EvidenceRef(kind: .fact, id: "fact-1", label: "近 3 个月均超支")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: minor, summary: "预算调整"),
            previewText: "把「\(category.name)」预算调到 \(minor) 分",
            autonomyLevel: "confirm",
            payloadJSON: """
            {"categoryID":"\(category.id.rawValue.uuidString)","monthlyMinor":\(minor)}
            """,
            idempotencyKey: "runner-budget-p0-\(minor)",
            at: now
        )
    }

    func testUndoOnFailedIsRejectedAsNotUndoable() async throws {
        let (store, _, category, runner) = try await makeFixture()
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        _ = try await runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(10))
        // 模拟"执行失败"形态：executing → failed（无撤销数据）
        _ = try await store.transitionActionEnvelope(
            id: proposed.envelope.id, to: .executing, at: now.addingTimeInterval(11), actor: "runtime"
        )
        _ = try await store.transitionActionEnvelope(
            id: proposed.envelope.id, to: .failed, at: now.addingTimeInterval(12),
            actor: "runtime", failureReason: "执行失败：模拟", undoJSON: nil
        )
        do {
            _ = try await runner.undo(id: proposed.envelope.id, at: now.addingTimeInterval(20))
            XCTFail(".failed 不该能撤销")
        } catch let error as ActionRunnerError {
            guard case .notUndoable(let state) = error, state == .failed else {
                return XCTFail("应是 notUndoable(.failed)，实际：\(error)")
            }
        }
    }

}

// MARK: - 测试替身

/// verify 永远抛错（模拟基础设施抖动：读回时网络/DB 不可用）。
struct ThrowingVerifyExecutor: ActionExecuting {
    let inner: ActionExecuting
    let capability: ActionCapability

    func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        try await inner.execute(payloadJSON: payloadJSON, envelopeID: envelopeID)
    }
    func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        throw ActionExecutionError.invalidPayload("模拟读回时基础设施故障")
    }
    func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        try await inner.undo(undoJSON: undoJSON, envelopeID: envelopeID)
    }
}

/// verify 永远返回读回不一致（模拟半生效）。
struct MismatchVerifyExecutor: ActionExecuting {
    let inner: ActionExecuting
    let capability: ActionCapability

    func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        try await inner.execute(payloadJSON: payloadJSON, envelopeID: envelopeID)
    }
    func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        .failed(reason: "读回校验不一致：1 笔分类没生效")
    }
    func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
        try await inner.undo(undoJSON: undoJSON, envelopeID: envelopeID)
    }
}

/// 记录批量调用的 metadata 替身。
final class RecordingMetadata: TransactionMetadataUpdating, @unchecked Sendable {
    var perItemCalls = 0
    var batchCalls: [[TransactionMetadataUpdate]] = []

    func updateTransactionMetadata(_ id: TransactionID, categoryID: CategoryID?, note: String?) async throws {
        perItemCalls += 1
    }
    func updateTransactionMetadataBatch(_ updates: [TransactionMetadataUpdate]) async throws {
        batchCalls.append(updates)
    }
}

/// 批量端口抛错的 metadata 替身。
final class ThrowingBatchMetadata: TransactionMetadataUpdating, @unchecked Sendable {
    var batchCalls = 0
    func updateTransactionMetadata(_ id: TransactionID, categoryID: CategoryID?, note: String?) async throws {
        XCTFail("失败路径不允许逐笔写（必须原子）")
    }
    func updateTransactionMetadataBatch(_ updates: [TransactionMetadataUpdate]) async throws {
        batchCalls += 1
        throw ActionExecutionError.invalidPayload("模拟端口故障")
    }
}
