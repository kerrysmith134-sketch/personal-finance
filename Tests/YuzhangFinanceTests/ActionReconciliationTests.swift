import XCTest
import YuzhangDomain
import YuzhangData
import YuzhangFinance

/// 审计 P0「Action 恢复 / 验收：中断后能够恢复或**明确进入对账**」。
///
/// 上一轮把"结果未知"落成 `.failed` + 文案——审计的原话是"把动作直接标为 failed，
/// 而不是进入结果未知、等待对账的状态"。文案再诚实，状态本身仍在说谎：
/// 统计把它算成失败、可靠性报告把它记成"没办成"、用户在"它做过什么"里看到"失败"。
/// 而实际情况是：**改动可能已经生效，只是没能确认**。
///
/// 这一轮给状态机一个显式的 `.needsReview`（待核对）：
///   executing → needsReview（读回异常 / 读回不一致 / 进程中断）
///   needsReview → verified（用户核对无误，且读回通过）
///   needsReview → failed（用户核对：确认未生效）
///   needsReview → revoked（用撤销数据回到执行前）
/// 两条硬约束：① 没有读回通过就不能进 verified（"未验证成功数为零"）；
/// ② needsReview 不计入失败率（不是失败），但必须出现在事件列表里（不能被吞掉）。
final class ActionReconciliationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_790_000_000)

    private struct Fixture {
        let store: LedgerStore
        let account: AccountID
        let category: CategoryRecord
        let runner: ActionEnvelopeRunner
    }

    private func makeFixture() async throws -> Fixture {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let category = try await store.createCategory(name: "核对分类", kind: .expense)
        let registry = ActionExecutorRegistry(executors: [
            BatchCategorizeExecutor(ledger: store, metadata: store),
        ])
        return Fixture(
            store: store, account: account.id, category: category,
            runner: ActionEnvelopeRunner(store: store, registry: registry)
        )
    }

    private func makeTransaction(_ store: LedgerStore, account: AccountID, name: String, note: String?) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            id: TransactionID(),
            idempotencyKey: IdempotencyKey("recon:\(name)"),
            type: .expense,
            amount: Money(unchecked: 2_500, currency: .cny),
            accountID: account,
            occurredAt: now.addingTimeInterval(-86_400),
            note: note, source: .manual
        ))
    }

    private func batchEnvelope(transactionIDs: [String], category: CategoryRecord, key: String) throws -> ActionEnvelope {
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
            idempotencyKey: key,
            at: now
        )
    }

    /// 直接构造指定状态的信封（公开 init 本就是给持久化层还原用的）。
    private func envelope(state: EnvelopeState, undoJSON: String?, capability: ActionCapability = .budgetAdjust) -> ActionEnvelope {
        ActionEnvelope(
            id: ActionEnvelopeID(), capability: capability, intent: "测试",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "事实")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 0, summary: "s"),
            previewText: "预览", autonomyLevel: "confirm", payloadJSON: "{}",
            undoJSON: undoJSON, state: state, idempotencyKey: "k-\(state.rawValue)",
            failureReason: state == .needsReview ? "结果未知" : nil,
            createdAt: now, updatedAt: now, authorizedAt: now, verifiedAt: nil, revokedAt: nil
        )
    }

    /// 让一笔交易进入 needsReview：执行成功（分类已改）→ 读回抛错。
    private func driveToNeedsReview(_ fx: Fixture, transaction: Transaction, key: String) async throws -> ActionEnvelope {
        let proposed = try await fx.runner.propose(
            try batchEnvelope(transactionIDs: [transaction.id.rawValue.uuidString], category: fx.category, key: key)
        )
        _ = try await fx.runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(10))
        let broken = ActionEnvelopeRunner(store: fx.store, registry: ActionExecutorRegistry(executors: [
            ThrowingVerifyExecutor(inner: BatchCategorizeExecutor(ledger: fx.store, metadata: fx.store), capability: .categorizeBatch),
        ]))
        return try await broken.executeAuthorized(id: proposed.envelope.id, at: now.addingTimeInterval(11)).envelope
    }

    // MARK: - 状态机

    // 第 99 轮：待核对的进出——executing 可进；可去 verified/failed/revoked；不能回到执行前态；非终态。
    func testNeedsReviewTransitions() {
        XCTAssertTrue(ActionEnvelopeMachine.canTransition(from: .executing, to: .needsReview))
        for exit in [EnvelopeState.verified, .failed, .revoked] {
            XCTAssertTrue(ActionEnvelopeMachine.canTransition(from: .needsReview, to: exit), "needsReview → \(exit) 必须允许")
        }
        for denied in [EnvelopeState.proposed, .authorized, .executing, .needsReview, .expired] {
            XCTAssertFalse(ActionEnvelopeMachine.canTransition(from: .needsReview, to: denied), "needsReview → \(denied) 必须拒绝")
        }
        XCTAssertFalse(ActionEnvelopeMachine.canTransition(from: .verified, to: .needsReview), "已验证的不能退回待核对")
        XCTAssertFalse(ActionEnvelopeMachine.canTransition(from: .failed, to: .needsReview), "失败是终态")
        XCTAssertFalse(EnvelopeState.needsReview.isTerminal, "待核对必须等人处理，不是终态")
        // 进待核对必须带原因（说清"什么未知"）。
        XCTAssertThrowsError(try ActionEnvelopeMachine.transition(envelope(state: .executing, undoJSON: nil), to: .needsReview, at: now))
    }

    // 第 100 轮：`canUndo` 是 UI 与 runner 的唯一判据——verified 或 needsReview 且带撤销数据。
    func testCanUndoPredicate() {
        XCTAssertTrue(envelope(state: .verified, undoJSON: "{}").canUndo)
        XCTAssertTrue(envelope(state: .needsReview, undoJSON: "{}").canUndo, "结果未知但带撤销数据 → 必须可撤销")
        XCTAssertFalse(envelope(state: .needsReview, undoJSON: nil).canUndo, "没有撤销数据就没有可恢复的东西")
        XCTAssertFalse(envelope(state: .failed, undoJSON: "{}").canUndo, "失败态不提供撤销")
        XCTAssertFalse(envelope(state: .proposed, undoJSON: nil).canUndo)
        XCTAssertTrue(envelope(state: .needsReview, undoJSON: nil).needsUserReview)
    }

    // MARK: - Runner：进入待核对

    // 第 101 轮：读回抛错 → **待核对**而不是失败；撤销数据保留；原因如实。
    func testVerifyThrowEntersNeedsReviewNotFailed() async throws {
        let fx = try await makeFixture()
        let t = try await makeTransaction(fx.store, account: fx.account, name: "午饭", note: "和同事")
        let envelope = try await driveToNeedsReview(fx, transaction: t, key: "recon-1")
        XCTAssertEqual(envelope.state, .needsReview, "结果未知不是失败（Unknown ≠ Failed）")
        XCTAssertNotNil(envelope.undoJSON)
        XCTAssertTrue(envelope.failureReason?.contains("结果未知") == true, envelope.failureReason ?? "")
        // 改动其实已经生效了——这正是不能叫"失败"的原因。
        let changed = try await fx.store.fetchTransaction(t.id)
        XCTAssertEqual(changed?.categoryID, fx.category.id)
    }

    // 第 102 轮：读回不一致（半生效）同样进待核对。
    func testVerifyMismatchEntersNeedsReview() async throws {
        let fx = try await makeFixture()
        let t = try await makeTransaction(fx.store, account: fx.account, name: "打车", note: nil)
        let proposed = try await fx.runner.propose(
            try batchEnvelope(transactionIDs: [t.id.rawValue.uuidString], category: fx.category, key: "recon-2")
        )
        _ = try await fx.runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(10))
        let broken = ActionEnvelopeRunner(store: fx.store, registry: ActionExecutorRegistry(executors: [
            MismatchVerifyExecutor(inner: BatchCategorizeExecutor(ledger: fx.store, metadata: fx.store), capability: .categorizeBatch),
        ]))
        let step = try await broken.executeAuthorized(id: proposed.envelope.id, at: now.addingTimeInterval(11))
        XCTAssertEqual(step.envelope.state, .needsReview)
        XCTAssertNotNil(step.envelope.undoJSON)
    }

    // MARK: - Runner：核对

    // 第 103 轮：用户"核对无误" → 读回（此刻基础设施已恢复）通过 → verified；撤销数据仍在，仍可撤销。
    func testResolveKeptVerifiesThenCompletes() async throws {
        let fx = try await makeFixture()
        let t = try await makeTransaction(fx.store, account: fx.account, name: "咖啡", note: nil)
        let pending = try await driveToNeedsReview(fx, transaction: t, key: "recon-3")

        let resolved = try await fx.runner.resolveNeedsReview(
            id: pending.id, decision: .kept, at: now.addingTimeInterval(60)
        )
        XCTAssertEqual(resolved.envelope.state, .verified)
        XCTAssertEqual(resolved.envelope.verifiedAt, now.addingTimeInterval(60), "verifiedAt 是核对通过的时刻")
        XCTAssertEqual(resolved.outcome?.status, .verified)
        XCTAssertNotNil(resolved.envelope.undoJSON, "核对通过后仍要能撤销")
        let undone = try await fx.runner.undo(id: pending.id, at: now.addingTimeInterval(70))
        XCTAssertEqual(undone.envelope.state, .revoked)
    }

    // 第 104 轮："核对无误"但读回**仍**不过 → 拒绝，信封留在待核对（未验证成功数为零）。
    func testResolveKeptWhenReadbackStillFailsIsRejected() async throws {
        let fx = try await makeFixture()
        let t = try await makeTransaction(fx.store, account: fx.account, name: "晚饭", note: nil)
        let pending = try await driveToNeedsReview(fx, transaction: t, key: "recon-4")
        let stillBroken = ActionEnvelopeRunner(store: fx.store, registry: ActionExecutorRegistry(executors: [
            ThrowingVerifyExecutor(inner: BatchCategorizeExecutor(ledger: fx.store, metadata: fx.store), capability: .categorizeBatch),
        ]))
        do {
            _ = try await stillBroken.resolveNeedsReview(id: pending.id, decision: .kept, at: now.addingTimeInterval(60))
            XCTFail("读回仍失败就不能标 verified")
        } catch let error as ActionRunnerError {
            guard case .reconcileReadbackFailed = error else {
                return XCTFail("应是 reconcileReadbackFailed，实际：\(error)")
            }
        }
        let unchanged = try await fx.store.fetchActionEnvelope(id: pending.id)
        XCTAssertEqual(unchanged?.state, .needsReview)
        XCTAssertNil(unchanged?.verifiedAt)
    }

    // 第 105 轮：用户"确认未生效" → failed，原因写明是用户的核对结论（可审计）。
    func testResolveDidNotApplyMarksFailedWithHonestReason() async throws {
        let fx = try await makeFixture()
        let t = try await makeTransaction(fx.store, account: fx.account, name: "地铁", note: nil)
        let pending = try await driveToNeedsReview(fx, transaction: t, key: "recon-5")
        let resolved = try await fx.runner.resolveNeedsReview(
            id: pending.id, decision: .didNotApply, at: now.addingTimeInterval(60)
        )
        XCTAssertEqual(resolved.envelope.state, .failed)
        XCTAssertTrue(resolved.envelope.failureReason?.contains("核对") == true, resolved.envelope.failureReason ?? "")
        let audit = try await fx.store.fetchActionAudit(envelopeID: pending.id)
        XCTAssertTrue(audit.contains { $0.event == EnvelopeState.failed.rawValue && $0.actor == "user" },
                      "核对结论要进审计：\(audit.map(\.event))")
    }

    // 第 106 轮：对非待核对的信封调用核对 → 明确报错，不改状态。
    func testResolveOnNonReviewStateThrows() async throws {
        let fx = try await makeFixture()
        let t = try await makeTransaction(fx.store, account: fx.account, name: "公交", note: nil)
        let proposed = try await fx.runner.propose(
            try batchEnvelope(transactionIDs: [t.id.rawValue.uuidString], category: fx.category, key: "recon-6")
        )
        _ = try await fx.runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(10))
        let done = try await fx.runner.executeAuthorized(id: proposed.envelope.id, at: now.addingTimeInterval(11))
        XCTAssertEqual(done.envelope.state, .verified)
        do {
            _ = try await fx.runner.resolveNeedsReview(id: proposed.envelope.id, decision: .kept, at: now.addingTimeInterval(20))
            XCTFail("verified 的信封不该能再核对")
        } catch let error as ActionRunnerError {
            guard case .notAwaitingReview(let state) = error, state == .verified else {
                return XCTFail("应是 notAwaitingReview(.verified)，实际：\(error)")
            }
        }
    }

    // 第 107 轮：待核对且**无**撤销数据（执行前被打断）→ 撤销报 missingUndoData（可行动），不是笼统拒绝。
    func testUndoFromNeedsReviewWithoutUndoDataIsActionable() async throws {
        let fx = try await makeFixture()
        let pending = try await fx.runner.propose(
            try batchEnvelope(transactionIDs: [], category: fx.category, key: "recon-7")
        ).envelope
        _ = try await fx.store.transitionActionEnvelope(
            id: pending.id, to: .authorized, at: now, actor: "user"
        )
        _ = try await fx.store.transitionActionEnvelope(
            id: pending.id, to: .executing, at: now, actor: "runtime"
        )
        _ = try await fx.store.transitionActionEnvelope(
            id: pending.id, to: .needsReview, at: now, actor: "runtime",
            failureReason: "执行被中断：结果未知", undoJSON: nil
        )
        do {
            _ = try await fx.runner.undo(id: pending.id, at: now)
            XCTFail("无撤销数据不该能撤销")
        } catch let error as ActionRunnerError {
            guard case .missingUndoData = error else {
                return XCTFail("应是 missingUndoData，实际：\(error)")
            }
        }
    }

    // MARK: - 统计口径：待核对不是失败，但也不能消失

    // 第 108 轮：结果回流——needsReview 不计入失败率（不是失败），也不计入已结案。
    func testOutcomeStatsTreatNeedsReviewAsUnsettled() {
        let stats = ActionOutcomeStats.compute(from: [
            envelope(state: .verified, undoJSON: "{}"),
            envelope(state: .verified, undoJSON: "{}"),
            envelope(state: .failed, undoJSON: nil),
            envelope(state: .needsReview, undoJSON: "{}"),
        ])
        let s = stats.stats(for: .budgetAdjust)!
        XCTAssertEqual(s.total, 4)
        XCTAssertEqual(s.failed, 1, "待核对不能算成失败")
        XCTAssertEqual(s.settled, 3, "待核对没结案，不进分母")
    }

    // 第 109 轮：可靠性报告——待核对要出现在事件列表（"待核对：…"），标题里计数，不混进"失败"。
    func testReliabilityReportSurfacesPendingReview() {
        let stats = ActionOutcomeStats.compute(from: [
            envelope(state: .verified, undoJSON: "{}"),
            envelope(state: .needsReview, undoJSON: "{}"),
        ])
        let report = AgentReliabilityReport.compose(stats: stats, envelopes: [
            envelope(state: .verified, undoJSON: "{}"),
            envelope(state: .needsReview, undoJSON: "{}"),
        ])
        XCTAssertTrue(report.incidents.contains { $0.hasPrefix("待核对") }, "\(report.incidents)")
        XCTAssertTrue(report.headline.contains("1 个结果待你核对"), report.headline)
        XCTAssertFalse(report.headline.contains("失败 1"), "待核对不是失败：\(report.headline)")
    }
}
