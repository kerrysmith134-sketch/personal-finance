import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance
@testable import YuzhangData

/// S1 第 4 步：**编排器**（authorize → execute → verify → verified → undo）。
/// 用真实 LedgerStore（FinanceTests 可依赖 Data）+ 真实执行器，只对"失败路径"用测试替身。
final class ActionEnvelopeRunnerTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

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

    private func budgetEnvelope(category: CategoryRecord, minor: Int64 = 150_000) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: .budgetAdjust,
            intent: "把测试分类预算调到 \(minor) 分",
            evidence: [EvidenceRef(kind: .fact, id: "fact-1", label: "近 3 个月均超支")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: minor, summary: "预算调整"),
            previewText: "把「测试编排」预算调到 \(minor) 分",
            autonomyLevel: "confirm",
            payloadJSON: """
            {"categoryID":"\(category.id.rawValue.uuidString)","monthlyMinor":\(minor)}
            """,
            idempotencyKey: "runner-budget-\(minor)",
            at: now
        )
    }

    // MARK: - Happy path：propose → authorize → execute → verified → undo

    func testFullLoopProposeAuthorizeExecuteVerifyRevoke() async throws {
        let (store, _, category, runner) = try await makeFixture()
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        XCTAssertEqual(proposed.envelope.state, .proposed)

        _ = try await runner.authorize(id: proposed.envelope.id, at: now.addingTimeInterval(10))
        let executed = try await runner.executeAuthorized(id: proposed.envelope.id, at: now.addingTimeInterval(11))
        XCTAssertEqual(executed.envelope.state, .verified, executed.outcome?.failureReason ?? "")
        XCTAssertNotNil(executed.envelope.undoJSON, "verified 必须带撤销数据（INV-22）")

        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertEqual(budgets.first { $0.categoryID == category.id }?.monthlyMinor, 150_000)

        let audit = try await store.fetchActionAudit(envelopeID: proposed.envelope.id)
        XCTAssertEqual(audit.map(\.event), ["proposed", "authorized", "executing", "verified"])

        let revoked = try await runner.undo(id: proposed.envelope.id, at: now.addingTimeInterval(20))
        XCTAssertEqual(revoked.envelope.state, .revoked)
        let after = try await store.fetchCategoryBudgets()
        XCTAssertNil(after.first { $0.categoryID == category.id }, "撤销回到执行前（原本没有预算）")
        let auditAfterUndo = try await store.fetchActionAudit(envelopeID: proposed.envelope.id)
        XCTAssertEqual(auditAfterUndo.last?.event, "revoked")
    }

    // MARK: - 授权闸门

    func testExecuteWithoutAuthorizationIsRejected() async throws {
        let (_, _, category, runner) = try await makeFixture()
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        do {
            _ = try await runner.executeAuthorized(id: proposed.envelope.id)
            XCTFail("未授权不能执行（INV-08）")
        } catch let error as ActionRunnerError {
            guard case .notAuthorized(let state) = error else {
                return XCTFail("期望 notAuthorized，实际 \(error)")
            }
            XCTAssertEqual(state, .proposed)
        }
    }

    /// 撤销只对"已完成"有效；proposed 状态不能撤。
    func testUndoBeforeVerificationIsRejected() async throws {
        let (_, _, category, runner) = try await makeFixture()
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        do {
            _ = try await runner.undo(id: proposed.envelope.id)
            XCTFail("未完成的动作没有可撤销的东西")
        } catch let error as ActionRunnerError {
            guard case .notUndoable(let state) = error else {
                return XCTFail("期望 notUndoable，实际 \(error)")
            }
            XCTAssertEqual(state, .proposed)
        }
    }

    // MARK: - 失败路径：执行成功但读回不一致 → failed（Execution ≠ Completion）

    /// 执行器 execute 自报成功、verify 却不一致 → 信封进**待核对**（结果未知，不是失败），绝不能 verified。
    /// （旧断言把它钉成 failed——那是把"可能已生效"说成"没办成"，审计 B 指出的正是这一点。）
    func testVerifyMismatchMarksEnvelopeNeedsReview() async throws {
        struct BrokenVerifyExecutor: ActionExecuting {
            let capability: ActionCapability = .budgetAdjust
            func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .executed(detail: "假装写入成功", undoJSON: "{}")
            }
            func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .failed(reason: "读回校验不一致：预算没生效")
            }
            func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .verified(detail: "ok")
            }
        }
        let (store, _, category, _) = try await makeFixture()
        let runner = ActionEnvelopeRunner(
            store: store, registry: ActionExecutorRegistry(executors: [BrokenVerifyExecutor()])
        )
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        _ = try await runner.authorize(id: proposed.envelope.id)
        let step = try await runner.executeAuthorized(id: proposed.envelope.id)
        XCTAssertEqual(step.envelope.state, .needsReview, "读回不一致 = 结果未知 → 待核对")
        XCTAssertNotEqual(step.envelope.state, .verified, "读回没通过绝不能 verified")
        XCTAssertTrue(step.envelope.failureReason?.contains("读回校验不一致：预算没生效") == true,
                      step.envelope.failureReason ?? "")
        XCTAssertEqual(step.envelope.undoJSON, "{}", "撤销数据要保留，供用户回退")
    }

    /// 执行器抛错 → failed 且带原因（不能留在 executing 卡死）。
    func testThrowingExecutorLeavesFailedState() async throws {
        struct ThrowingExecutor: ActionExecuting {
            let capability: ActionCapability = .budgetAdjust
            func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                throw ActionExecutionError.preconditionFailed("目标不存在")
            }
            func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .failed(reason: "n/a")
            }
            func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .failed(reason: "n/a")
            }
        }
        let (store, _, category, _) = try await makeFixture()
        let runner = ActionEnvelopeRunner(
            store: store, registry: ActionExecutorRegistry(executors: [ThrowingExecutor()])
        )
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        _ = try await runner.authorize(id: proposed.envelope.id)
        let step = try await runner.executeAuthorized(id: proposed.envelope.id)
        XCTAssertEqual(step.envelope.state, .failed)
        XCTAssertTrue(step.envelope.failureReason?.contains("目标不存在") ?? false,
                      step.envelope.failureReason ?? "nil")
    }

    /// 撤销读回失败 → 保持 verified 并抛错（不能谎报 revoked）。
    func testUndoVerificationFailureKeepsVerified() async throws {
        struct BadUndoExecutor: ActionExecuting {
            let capability: ActionCapability = .budgetAdjust
            func execute(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .executed(detail: "ok", undoJSON: "{}")
            }
            func verify(payloadJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .verified(detail: "ok")
            }
            func undo(undoJSON: String, envelopeID: ActionEnvelopeID) async throws -> ActionExecutionOutcome {
                .failed(reason: "撤销后读回不一致")
            }
        }
        let (store, _, category, _) = try await makeFixture()
        let runner = ActionEnvelopeRunner(
            store: store, registry: ActionExecutorRegistry(executors: [BadUndoExecutor()])
        )
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        _ = try await runner.authorize(id: proposed.envelope.id)
        _ = try await runner.executeAuthorized(id: proposed.envelope.id)
        do {
            _ = try await runner.undo(id: proposed.envelope.id)
            XCTFail("撤销未确认不能报成功")
        } catch let error as ActionRunnerError {
            guard case .undoVerificationFailed = error else {
                return XCTFail("期望 undoVerificationFailed，实际 \(error)")
            }
        }
        let after = try await store.fetchActionEnvelope(id: proposed.envelope.id)
        XCTAssertEqual(after?.state, .verified, "撤销失败时保持 verified（诚实），不能标 revoked")
    }

    /// 用户"不做"：proposed → expired，留档且不会再显示。
    func testDismissProposalExpiresWithReason() async throws {
        let (store, _, category, runner) = try await makeFixture()
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        let dismissed = try await runner.dismiss(id: proposed.envelope.id)
        XCTAssertEqual(dismissed.envelope.state, .expired)
        let audit = try await store.fetchActionAudit(envelopeID: proposed.envelope.id)
        XCTAssertEqual(audit.last?.event, "expired")
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertNil(budgets.first { $0.categoryID == category.id }, "不做就不能有任何副作用")
    }

    /// 缺执行器的能力：明确抛错（未知能力不能静默成功）。
    func testMissingExecutorIsRejected() async throws {
        let (store, _, category, _) = try await makeFixture()
        let runner = ActionEnvelopeRunner(store: store, registry: ActionExecutorRegistry(executors: []))
        let proposed = try await runner.propose(try budgetEnvelope(category: category))
        _ = try await runner.authorize(id: proposed.envelope.id)
        do {
            _ = try await runner.executeAuthorized(id: proposed.envelope.id)
            XCTFail("没有执行器必须失败")
        } catch let error as ActionRunnerError {
            guard case .executorMissing = error else {
                return XCTFail("期望 executorMissing，实际 \(error)")
            }
        }
        let after = try await store.fetchActionEnvelope(id: proposed.envelope.id)
        XCTAssertEqual(after?.state, .authorized, "找不到执行器时不能改状态")
    }
}
