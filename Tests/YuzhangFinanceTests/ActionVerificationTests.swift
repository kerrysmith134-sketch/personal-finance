import XCTest
import YuzhangDomain
import YuzhangTrust
@testable import YuzhangFinance

/// Action 三段式验证 / 对账 / 预算 / 准备（prepare ≠ execute）。
/// Release Gate：False Completion = 0、Unknown misclassification = 0、Blind retry = 0。
final class ActionVerificationTests: XCTestCase {
    private let actionID = ActionID()

    // MARK: 三段式验证

    func testCompletionRequiresAllThreeStages() {
        let complete = ActionVerifier.verify(
            actionID: actionID,
            transport: .passed(evidence: "API 200"),
            domain: .passed(evidence: "目标已存在"),
            financial: .passed(evidence: "账本余额符合预期")
        )
        XCTAssertTrue(complete.isComplete)
        XCTAssertTrue(complete.failedStages.isEmpty)

        // L1 成功但 L2 未确认 → 绝不能算完成（False Completion = 0）
        let partial = ActionVerifier.verify(
            actionID: actionID,
            transport: .passed(evidence: "API 200"),
            domain: .unknown(reason: "读回超时"),
            financial: .notApplicable(reason: "无财务效果")
        )
        XCTAssertFalse(partial.isComplete, "传输成功 ≠ 完成（INV-09）")
        XCTAssertEqual(partial.failedStages, [.domain])
        XCTAssertTrue(partial.hasUnknown, "未确认阶段应转对账")
    }

    func testNonFinancialActionMarksFinancialNotApplicable() {
        let verification = ActionVerifier.verifyNonFinancial(
            actionID: actionID,
            transport: .passed(evidence: "已调度"),
            domain: .passed(evidence: "通知已注册")
        )
        XCTAssertTrue(verification.isComplete, "无财务效果动作 L3 显式 NotApplicable，而非跳过")
        XCTAssertEqual(verification.stages[.financial], .notApplicable(reason: "该动作不产生财务效果"))
    }

    func testFailedStageBlocksCompletion() {
        let verification = ActionVerifier.verify(
            actionID: actionID, transport: .passed(evidence: "ok"),
            domain: .failed(reason: "目标未创建"), financial: .notApplicable(reason: "无")
        )
        XCTAssertFalse(verification.isComplete)
        XCTAssertEqual(verification.failedStages, [.domain])
    }

    // MARK: 对账

    func testReconcileConfirmsSuccessWhenEffectPresent() async {
        let result = await Reconciler.reconcile(actionID: actionID, probe: {
            .effectPresent(evidence: "目标已存在且金额一致")
        })
        XCTAssertEqual(result, .confirmedSucceeded(evidence: "目标已存在且金额一致"))
    }

    func testReconcileStaysUnknownWhenEffectAbsentPersistently() async {
        // 「一次没看到」不等于失败 → 多次探测后仍为 unknown，绝不改判为 failed
        let result = await Reconciler.reconcile(actionID: actionID, probe: {
            .effectAbsent(reason: "目标不存在")
        }, maxAttempts: 3)
        guard case .stillUnknown(let reason) = result else {
            return XCTFail("不得把「没看到」判成失败（INV-10）")
        }
        XCTAssertTrue(reason.contains("仍未确认"))
    }

    func testReconcileConfirmsFailureOnlyWhenProbeSaysSo() async {
        let result = await Reconciler.reconcile(actionID: actionID, probe: {
            .indeterminate(reason: "网络不可达")
        })
        guard case .stillUnknown = result else { return XCTFail("不确定必须保持 unknown") }
    }

    // MARK: 预算（与 Attention Budget 分离）

    func testFinancialMutationBudgetIsTwoPerDay() {
        var budget = ActionBudget.from(PolicyRegistry.default)
        XCTAssertEqual(budget.canPropose(.createTransaction), .allowed)
        _ = budget.consume(.createTransaction)
        _ = budget.consume(.createTransaction)
        XCTAssertEqual(budget.canPropose(.createTransaction),
                       .denied(reason: "今日金融变更已达上限 2 条"),
                       "金融变更 ≤2/天")
        // 低风险额度不受影响（两类预算独立计数）
        XCTAssertEqual(budget.canPropose(.createReminder), .allowed)
    }

    func testLowRiskBudgetIsFivePerDay() {
        var budget = ActionBudget.from(PolicyRegistry.default)
        for _ in 0..<5 { _ = budget.consume(.createReminder) }
        XCTAssertEqual(budget.canPropose(.createReminder), .denied(reason: "今日低风险动作已达上限 5 条"))
    }

    func testHighRiskIsZeroByDefault() {
        let budget = ActionBudget.from(PolicyRegistry.default)
        XCTAssertEqual(budget.canPropose(.prepareTransfer),
                       .denied(reason: "高风险动作默认不允许自动准备（需显式确认）"))
    }

    func testBudgetConsumeRespectsLimits() {
        var budget = ActionBudget(lowRiskPerDay: 1, financialPerDay: 1)
        XCTAssertTrue(budget.consume(.scheduleReview))
        XCTAssertFalse(budget.consume(.scheduleReview), "超限不得消耗")
        XCTAssertTrue(budget.consume(.updateBudget), "金融变更额度独立")
        XCTAssertFalse(budget.consume(.updateBudget))
    }

    // MARK: 动作类型分类

    func testActionTypeRiskClassification() {
        XCTAssertEqual(ActionType.scheduleReview.risk, .r1)
        XCTAssertEqual(ActionType.createTransaction.risk, .r3)
        XCTAssertEqual(ActionType.prepareTransfer.risk, .r4)
        XCTAssertTrue(ActionType.createReminder.isExecutableAutomatically)
        XCTAssertFalse(ActionType.prepareTransfer.isExecutableAutomatically,
                       "外部副作用不可自动执行")
        XCTAssertTrue(ActionType.preparePayment.isPreparable)
        XCTAssertFalse(ActionType.createGoal.isPreparable)
        XCTAssertFalse(ActionType.scheduleReview.hasFinancialEffect)
        XCTAssertTrue(ActionType.updateBudget.hasFinancialEffect)
    }

    // MARK: 准备 ≠ 执行

    func testPrepareTransferOnlyPrepares() {
        let outcome = ActionPreparer.prepare(
            actionID: actionID, type: .prepareTransfer,
            summary: "转账 ¥2,000 给 房东", amountMinor: 200_000, currency: .cny,
            proof: .approved(actionID: actionID)
        )
        guard case .prepared(let prepared) = outcome else { return XCTFail("应产出准备结果") }
        XCTAssertEqual(prepared.type, .prepareTransfer)
        XCTAssertEqual(prepared.amountMinor, 200_000)
        XCTAssertTrue(prepared.requiresExplicitConfirmation, "prepareTransfer ≠ executeTransfer")
    }

    func testPrepareLocalActionIsNotPreparable() {
        let outcome = ActionPreparer.prepare(
            actionID: actionID, type: .createGoal, summary: "建目标",
            amountMinor: 100, currency: .cny, proof: .approved(actionID: actionID)
        )
        guard case .notPreparable = outcome else { return XCTFail("本地动作应直接执行而非准备") }
    }

    func testPrepareRejectedWhenDenied() {
        let outcome = ActionPreparer.prepare(
            actionID: actionID, type: .prepareTransfer, summary: "转账",
            amountMinor: 200_000, currency: .cny, proof: .denied(actionID: actionID)
        )
        guard case .rejected(let reason) = outcome else { return XCTFail("授权被拒必须拒绝") }
        XCTAssertTrue(reason.contains("授权未通过"))
    }
}
