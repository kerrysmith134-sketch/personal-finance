import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI
import YuzhangProduct

/// AppModel 拆分·第二梯队：Ask 路由 / Agent 结果应用 / 动作结果文案——下沉 Product 后可测。
final class AppModelServicesTests: XCTestCase {
    // MARK: Ask 路由（第 134–138 轮）

    func testDecisionQuestionRoutesToDecision() {
        XCTAssertEqual(AskRouter.route(question: "该不该换个新手机", hasVerifiedLedger: true), .decision)
    }

    func testWhatIfRoutesToScenarioOnlyWithVerifiedLedger() {
        let withLedger = AskRouter.route(question: "如果每月少花 500", hasVerifiedLedger: true)
        guard case .scenario(let q) = withLedger else { return XCTFail("应是 scenario：\(withLedger)") }
        XCTAssertEqual(q.monthlyExpenseDeltaMinor, -50_000)
        XCTAssertEqual(q.horizonDays, 30)
        // 没有已验证账本视图：假设问题不能算（C-45）→ 往下走
        let without = AskRouter.route(question: "如果每月少花 500", hasVerifiedLedger: false)
        XCTAssertEqual(without, .analysis)
    }

    func testDebtQuestionRoutesToDebt() {
        XCTAssertEqual(AskRouter.route(question: "房贷 100 万 30 年 4.1% 每月还多少", hasVerifiedLedger: true), .debt)
    }

    func testEverythingElseRoutesToAnalysis() {
        XCTAssertEqual(AskRouter.route(question: "这个月为什么花这么多", hasVerifiedLedger: true), .analysis)
        XCTAssertEqual(AskRouter.route(question: "我的钱都去哪了", hasVerifiedLedger: false), .analysis)
    }

    // 决策优先于假设：同时命中时走决策（与冻结设计一致）。
    func testDecisionBeatsScenarioWhenBothMatch() {
        let route = AskRouter.route(question: "该不该买 ¥3,000 的电脑", hasVerifiedLedger: true)
        XCTAssertEqual(route, .decision)
    }

    // MARK: Agent 结果应用（第 139–141 轮）

    private func turn(usedAI: Bool, tools: [String], answer: String = "", fallback: String? = nil) -> AgentTurn {
        AgentTurn(
            answer: answer, toolCalls: tools.map { ToolCall(tool: $0, arguments: [:]) },
            toolResults: [], usedAI: usedAI, fallbackReason: fallback
        )
    }

    func testKernelAnswerIsPresentedWithToolNames() {
        let p = AgentOutcomeApplication.presentation(
            for: turn(usedAI: true, tools: ["get_cashflow"], answer: "本月收入…"), trace: nil
        )
        XCTAssertEqual(p, .kernelAnswer(answer: "本月收入…", toolNames: ["get_cashflow"]))
    }

    func testFirewallBlockedIsReportedAsBlockedNotDegraded() {
        let p = AgentOutcomeApplication.presentation(for: turn(usedAI: false, tools: ["get_spending"]), trace: nil)
        XCTAssertEqual(p, .blocked(toolNames: ["get_spending"]), "工具跑了就被拦 ≠ 没用上 AI：证据链仍在")
    }

    func testDegradedPrefersHumanReadableFallbackReason() {
        let trace = AgentRuntimeTrace(resumed: false, planningRetries: 0, elapsedSeconds: 0.5, degradedReason: "deadline")
        let p = AgentOutcomeApplication.presentation(
            for: turn(usedAI: false, tools: [], fallback: "运行时限 12s 已到"), trace: trace
        )
        XCTAssertEqual(p, .degraded(reason: "运行时限 12s 已到"))
        let silent = AgentOutcomeApplication.presentation(for: turn(usedAI: false, tools: []), trace: nil)
        XCTAssertEqual(silent, .degraded(reason: "原因未知"), "没有原因也不能留空")
    }

    // MARK: 动作结果文案（第 142–145 轮）

    func testApproveCopyIsHonestPerState() {
        XCTAssertEqual(ActionOutcomeCopy.approve(state: .verified, preview: "调预算", failureReason: nil),
                       .init(text: "已办：调预算（可撤销）", isError: false))
        let review = ActionOutcomeCopy.approve(state: .needsReview, preview: "调预算", failureReason: "x")
        XCTAssertTrue(review.text.contains("核对"), review.text)
        XCTAssertTrue(review.isError)
        XCTAssertFalse(review.text.contains("已办"), "结果未知不能说已办")
        XCTAssertEqual(ActionOutcomeCopy.approve(state: .failed, preview: "调预算", failureReason: "目标分类不存在"),
                       .init(text: "没能完成：目标分类不存在", isError: true))
    }

    func testUndoCopyNeverClaimsSuccessWhenNotRevoked() {
        XCTAssertEqual(ActionOutcomeCopy.undo(revoked: false, preview: "x"),
                       .init(text: "撤销未完成，请稍后重试", isError: true))
        XCTAssertEqual(ActionOutcomeCopy.undo(revoked: true, preview: "x"),
                       .init(text: "已撤销：x", isError: false))
    }

    func testResolveCopyAndFailureCopy() {
        XCTAssertEqual(ActionOutcomeCopy.resolve(state: .verified, preview: "y").text, "核对无误，已保留：y")
        XCTAssertEqual(ActionOutcomeCopy.resolve(state: .failed, preview: "y").text, "已记录：这笔改动未生效")
        let readback = ActionOutcomeCopy.resolveFailure(.reconcileReadbackFailed("读回仍不一致"), message: "ignored")
        XCTAssertTrue(readback.contains("读回仍不一致") && readback.contains("撤销"), readback)
        XCTAssertTrue(ActionOutcomeCopy.resolveFailure(.notFound(ActionEnvelopeID()), message: "找不到")
            .contains("核对失败：找不到"))
    }
}
