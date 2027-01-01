import XCTest
import YuzhangDomain
import YuzhangData
import YuzhangFinance
import YuzhangShared

/// 审计 D 第 5 点：「撤销使用完整快照并检查当前版本，避免覆盖用户后来做出的修改」。
///
/// 场景：代理把餐饮预算调到 ¥1,500（已验证）→ 三天后用户自己改成 ¥800 → 点"撤销"。
/// 旧实现直接把预算写回执行前的值——用户三天的修改**被静默覆盖**，界面还提示"已撤销"。
/// 撤销的契约应该是：恢复"代理造成的那一改动"，而且**只在这一改动还在原样时**才动手；
/// 用户动过 → 拒绝并说明（`undoConflict`），账本一字不改。
///
/// 顺带：批量改分类的撤销此前逐笔写（与执行的单事务口径不一致），本轮一并原子化。
final class ActionUndoConflictTests: XCTestCase {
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
        let category = try await store.createCategory(name: "撤销检查分类", kind: .expense)
        let registry = ActionExecutorRegistry(executors: [
            BudgetAdjustExecutor(budgets: store, categories: store),
            BatchCategorizeExecutor(ledger: store, metadata: store),
            GoalCreateExecutor(goals: store, deleting: store, clock: FixedClock(now)),
        ])
        return Fixture(store: store, account: account.id, category: category,
                       runner: ActionEnvelopeRunner(store: store, registry: registry))
    }

    private func makeTransaction(_ store: LedgerStore, account: AccountID, name: String, note: String?) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            id: TransactionID(), idempotencyKey: IdempotencyKey("conflict:\(name)"),
            type: .expense, amount: Money(unchecked: 1_200, currency: .cny), accountID: account,
            occurredAt: now.addingTimeInterval(-86_400), note: note, source: .manual
        ))
    }

    /// 提议 → 授权 → 执行 → 验证，拿到 verified 的信封。
    private func executeVerified(_ runner: ActionEnvelopeRunner, _ envelope: ActionEnvelope) async throws -> ActionEnvelope {
        let proposed = try await runner.propose(envelope)
        _ = try await runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(1))
        return try await runner.executeAuthorized(id: proposed.envelope.id, at: now.addingTimeInterval(2)).envelope
    }

    private func budgetEnvelope(_ category: CategoryRecord, minor: Int64) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: .budgetAdjust, intent: "预算调到 \(minor) 分",
            evidence: [EvidenceRef(kind: .fact, id: "f1", label: "近 3 个月均超支")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: minor, summary: "预算调整"),
            previewText: "把预算调到 \(minor) 分", autonomyLevel: "confirm",
            payloadJSON: #"{"categoryID":"\#(category.id.rawValue.uuidString)","monthlyMinor":\#(minor)}"#,
            idempotencyKey: "conflict-budget-\(minor)", at: now
        )
    }

    // MARK: - 预算

    // 第 114 轮：执行后用户自己改了预算 → 撤销必须拒绝，用户的值原样保留。
    func testUndoBudgetRefusedAfterUserEdit() async throws {
        let fx = try await makeFixture()
        _ = try await fx.store.setCategoryBudget(categoryID: fx.category.id, monthlyMinor: 1_000_00)
        let verified = try await executeVerified(fx.runner, try budgetEnvelope(fx.category, minor: 1_500_00))
        XCTAssertEqual(verified.state, .verified)

        // 三天后用户自己改
        _ = try await fx.store.setCategoryBudget(categoryID: fx.category.id, monthlyMinor: 800_00)

        do {
            _ = try await fx.runner.undo(id: verified.id, at: now.addingTimeInterval(3 * 86_400))
            XCTFail("用户改过的预算不能被撤销覆盖")
        } catch let error as ActionExecutionError {
            guard case .undoConflict(let message) = error else {
                return XCTFail("应是 undoConflict，实际：\(error)")
            }
            XCTAssertTrue(message.contains("改过"), message)
        }
        let budget = try await fx.store.fetchCategoryBudgets().first { $0.categoryID == fx.category.id }
        XCTAssertEqual(budget?.monthlyMinor, 800_00, "用户的修改必须原样保留")
        let envelope = try await fx.store.fetchActionEnvelope(id: verified.id)
        XCTAssertEqual(envelope?.state, .verified, "撤销没发生，状态不变")
    }

    // 第 115 轮：没人动过 → 撤销照常恢复执行前的值。
    func testUndoBudgetStillWorksWhenUntouched() async throws {
        let fx = try await makeFixture()
        _ = try await fx.store.setCategoryBudget(categoryID: fx.category.id, monthlyMinor: 1_000_00)
        let verified = try await executeVerified(fx.runner, try budgetEnvelope(fx.category, minor: 1_500_00))
        let undone = try await fx.runner.undo(id: verified.id, at: now.addingTimeInterval(86_400))
        XCTAssertEqual(undone.envelope.state, .revoked)
        let budget = try await fx.store.fetchCategoryBudgets().first { $0.categoryID == fx.category.id }
        XCTAssertEqual(budget?.monthlyMinor, 1_000_00)
    }

    // MARK: - 批量改分类

    private func batchEnvelope(_ transactions: [Transaction], category: CategoryRecord, key: String) throws -> ActionEnvelope {
        let ids = transactions.map { "\"\($0.id.rawValue.uuidString)\"" }.joined(separator: ",")
        return try ActionEnvelope.propose(
            capability: .categorizeBatch, intent: "批量归类",
            evidence: [EvidenceRef(kind: .fact, id: "f1", label: "学习映射命中")],
            impact: ActionImpact(affectedCount: transactions.count, amountMinorDelta: 0, summary: "批量归类"),
            previewText: "批量改分类", autonomyLevel: "confirm",
            payloadJSON: #"{"transactionIDs":[\#(ids)],"categoryID":"\#(category.id.rawValue.uuidString)"}"#,
            idempotencyKey: key, at: now
        )
    }

    // 第 116 轮：执行后用户把其中一笔改到别的分类 → 撤销整体拒绝（不覆盖、也不部分恢复）。
    func testUndoBatchRefusedWhenUserRecategorizedOne() async throws {
        let fx = try await makeFixture()
        let other = try await fx.store.createCategory(name: "用户自己的分类", kind: .expense)
        let t1 = try await makeTransaction(fx.store, account: fx.account, name: "一", note: "备注一")
        let t2 = try await makeTransaction(fx.store, account: fx.account, name: "二", note: "备注二")
        let verified = try await executeVerified(fx.runner, try batchEnvelope([t1, t2], category: fx.category, key: "conflict-batch-1"))

        _ = try await fx.store.updateTransactionMetadata(t2.id, categoryID: other.id, note: "备注二")

        do {
            _ = try await fx.runner.undo(id: verified.id, at: now.addingTimeInterval(86_400))
            XCTFail("用户改过的分类不能被撤销覆盖")
        } catch let error as ActionExecutionError {
            guard case .undoConflict(let message) = error else {
                return XCTFail("应是 undoConflict，实际：\(error)")
            }
            XCTAssertTrue(message.contains("2") || message.contains(t2.id.rawValue.uuidString), "要点名是哪一笔：\(message)")
        }
        let c1 = try await fx.store.fetchTransaction(t1.id)
        let c2 = try await fx.store.fetchTransaction(t2.id)
        XCTAssertEqual(c2?.categoryID, other.id, "用户改的那笔保持用户的分类")
        XCTAssertEqual(c1?.categoryID, fx.category.id, "其余笔也不动（撤销是原子的：要么全恢复要么全不动）")
        XCTAssertEqual(c2?.note, "备注二")
    }

    // 第 117 轮：批量撤销走**单次批量端口**（与执行同口径），且原备注保留。
    func testBatchUndoIsAtomicAndKeepsNotes() async throws {
        let fx = try await makeFixture()
        let t1 = try await makeTransaction(fx.store, account: fx.account, name: "三", note: "备注三")
        let t2 = try await makeTransaction(fx.store, account: fx.account, name: "四", note: "备注四")
        let recording = RecordingMetadata()
        let ledgerOnly = BatchCategorizeExecutor(ledger: fx.store, metadata: fx.store)
        let executed = try await ledgerOnly.execute(
            payloadJSON: try batchEnvelope([t1, t2], category: fx.category, key: "k").payloadJSON,
            envelopeID: ActionEnvelopeID()
        )
        // 用记录型替身做撤销：验证调用形态
        let undoExecutor = BatchCategorizeExecutor(ledger: fx.store, metadata: recording)
        _ = try await undoExecutor.undo(undoJSON: executed.undoJSON!, envelopeID: ActionEnvelopeID())
        XCTAssertEqual(recording.batchCalls.count, 1, "撤销必须一次批量调用")
        XCTAssertEqual(recording.perItemCalls, 0, "撤销不允许逐笔写")
        XCTAssertEqual(recording.batchCalls.first?.map(\.note), ["备注三", "备注四"], "撤销携带原备注（nil 会清空）")
    }

    // MARK: - 目标

    // 第 118 轮：代理建了目标 → 用户后来改了金额 → 撤销（=删除）必须拒绝，否则删掉的是用户的目标。
    func testUndoGoalRefusedAfterUserEdit() async throws {
        let fx = try await makeFixture()
        let envelope = try ActionEnvelope.propose(
            capability: .goalCreate, intent: "建目标",
            evidence: [EvidenceRef(kind: .fact, id: "f1", label: "月结余")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 500_000, summary: "目标"),
            previewText: "建一个「旅行基金」目标", autonomyLevel: "confirm",
            payloadJSON: #"{"name":"旅行基金","targetMinor":500000,"currency":"CNY"}"#,
            idempotencyKey: "conflict-goal-1", at: now
        )
        let verified = try await executeVerified(fx.runner, envelope)
        let goal = try await fx.store.fetchGoals().first { $0.name == "旅行基金" }
        let goalID = try XCTUnwrap(goal?.id)
        _ = try await fx.store.updateGoal(id: goalID, name: "旅行基金", targetMinor: 900_000, deadline: nil)

        do {
            _ = try await fx.runner.undo(id: verified.id, at: now.addingTimeInterval(86_400))
            XCTFail("用户改过的目标不能被撤销删除")
        } catch let error as ActionExecutionError {
            guard case .undoConflict = error else {
                return XCTFail("应是 undoConflict，实际：\(error)")
            }
        }
        let still = try await fx.store.findGoal(id: goalID)
        XCTAssertEqual(still?.targetMinor, 900_000, "用户的目标必须保留")
    }

    // 第 119 轮：没人动过 → 删除照常。
    func testUndoGoalStillWorksWhenUntouched() async throws {
        let fx = try await makeFixture()
        let envelope = try ActionEnvelope.propose(
            capability: .goalCreate, intent: "建目标",
            evidence: [EvidenceRef(kind: .fact, id: "f1", label: "月结余")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 300_000, summary: "目标"),
            previewText: "建一个「新电脑」目标", autonomyLevel: "confirm",
            payloadJSON: #"{"name":"新电脑","targetMinor":300000,"currency":"CNY"}"#,
            idempotencyKey: "conflict-goal-2", at: now
        )
        let verified = try await executeVerified(fx.runner, envelope)
        let undone = try await fx.runner.undo(id: verified.id, at: now.addingTimeInterval(86_400))
        XCTAssertEqual(undone.envelope.state, .revoked)
        let goals = try await fx.store.fetchGoals()
        XCTAssertFalse(goals.contains { $0.name == "新电脑" })
    }

    // MARK: - 旧数据兼容

    // 第 120 轮：本轮之前落库的 undoJSON 没有"执行后快照"字段 → 无法比对 → 照旧撤销（不拦旧账）。
    func testLegacyUndoJSONWithoutSnapshotStillUndoes() async throws {
        let fx = try await makeFixture()
        let t = try await makeTransaction(fx.store, account: fx.account, name: "旧账", note: "旧备注")
        let legacy = #"{"entries":[{"transactionID":"\#(t.id.rawValue.uuidString)","previousCategoryID":null}]}"#
        let executor = BatchCategorizeExecutor(ledger: fx.store, metadata: fx.store)
        try await executor.checkUndoPreconditions(undoJSON: legacy, envelopeID: ActionEnvelopeID())
        _ = try await executor.undo(undoJSON: legacy, envelopeID: ActionEnvelopeID())
        let restored = try await fx.store.fetchTransaction(t.id)
        XCTAssertEqual(restored?.categoryID, nil)
        XCTAssertEqual(restored?.note, "旧备注")
    }
}
