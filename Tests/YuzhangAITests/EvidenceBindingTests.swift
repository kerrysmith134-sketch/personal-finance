import XCTest
import YuzhangShared
@testable import YuzhangAI

/// 审计 P2-1「结构化证据绑定」+「AgentRuntime 降级保留 toolResults」。
///
/// 数字防火墙只保证"数字来自工具输出"（集合级）。它拦不住语义归属错：
/// 收入 20,000 与支出 15,000 都在集合里，模型把两个数说反照样放行。
/// 证据卡给每个数值绑定 (值/币种/单位/指标类型/来源工具/来源字段/账本版本/计算口径)，
/// 语义检查在渲染后核对"说法里的标签"与"证据里的类型"——冲突就整条拒绝。
final class EvidenceBindingTests: XCTestCase {
    private func results(_ outputs: [(tool: String, output: String)]) -> [ToolResult] {
        outputs.map { ToolResult(call: ToolCall(tool: $0.tool), output: $0.output, isError: false) }
    }

    // MARK: Claim 绑定

    // 第 197 轮：每个槽位生成完整证据卡（九个字段逐一有值）。
    func testClaimsBindAllEvidenceFields() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_income_minor":200000,"month_expense_minor":150000,"month_net_minor":50000,"month_savings_rate":25}"#),
        ]))
        let claims = EvidenceBinder.claims(from: annotated.slots, ledgerVersion: 42, currency: "CNY")
        XCTAssertEqual(claims.count, 4)
        let income = claims.first { $0.sourceField == "month_income_minor" }!
        XCTAssertEqual(income.sourceTool, "get_cashflow")
        XCTAssertEqual(income.metricType, .income)
        XCTAssertEqual(income.unit, "minor")
        XCTAssertEqual(income.currency, "CNY")
        XCTAssertEqual(income.numericValue, 200_000)
        XCTAssertEqual(income.ledgerVersion, 42)
        XCTAssertEqual(income.renderedValue, "¥2,000")
        XCTAssertTrue(income.calculationTrace.contains("get_cashflow") && income.calculationTrace.contains("minor"),
                      income.calculationTrace)
        let rate = claims.first { $0.sourceField == "month_savings_rate" }!
        XCTAssertEqual(rate.unit, "percent")
        XCTAssertNil(rate.currency, "百分比不是钱，不绑币种")
        XCTAssertEqual(rate.metricType, .savings)
    }

    // 第 198 轮：字段名 → 指标类型（确定性关键词表）。
    func testMetricTypeInference() {
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "month_income_minor"), .income)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "month_expense_minor"), .expense)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "month_net_minor"), .net)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "liquid_minor"), .balance)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "minimum_minor"), .balance)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "net_worth_minor"), .netWorth)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "liabilities_minor"), .liability)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "months_saved"), .savings)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "interest_saved_minor"), .savings)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "goal_days_delta"), .days)
        XCTAssertEqual(EvidenceBinder.metricType(forLeaf: "weekend_intensity"), .other)
    }

    // MARK: 语义一致性

    private func claims(_ annotated: AnnotatedAnswer) -> [EvidenceClaim] {
        EvidenceBinder.claims(from: annotated.slots, ledgerVersion: 1, currency: "CNY")
    }

    // 第 199 轮（核心）：说法与证据一致 → 没有违规。
    func testConsistentAnswerHasNoViolations() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_income_minor":200000,"month_expense_minor":150000}"#),
        ]))
        let income = annotated.slots.values.first { $0.path.hasSuffix("month_income_minor") }!
        let expense = annotated.slots.values.first { $0.path.hasSuffix("month_expense_minor") }!
        let text = "本月收入 {{\(income.id)}}，支出 {{\(expense.id)}}"
        let rendered = "本月收入 ¥2,000，支出 ¥1,500"
        XCTAssertEqual(ClaimConsistencyChecker.violations(in: rendered, claims: claims(annotated)), [])
    }

    // 第 200 轮（核心）：把收入写成支出 → 语义违规，点名槽位与说法。
    func testSwappedIncomeAndExpenseIsFlagged() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_income_minor":200000,"month_expense_minor":150000}"#),
        ]))
        let income = annotated.slots.values.first { $0.path.hasSuffix("month_income_minor") }!
        let expense = annotated.slots.values.first { $0.path.hasSuffix("month_expense_minor") }!
        // 模型把两个槽位写反：income 的值被说成"支出"，expense 的值被说成"收入"
        let rendered = "本月支出 ¥2,000，收入 ¥1,500"
        let violations = ClaimConsistencyChecker.violations(in: rendered, claims: claims(annotated))
        XCTAssertEqual(violations.count, 2, "\(violations)")
        let incomeViolation = violations.first { $0.claimID == income.id }
        XCTAssertEqual(incomeViolation?.expected, .income)
        XCTAssertEqual(incomeViolation?.calledAs, .expense)
        XCTAssertEqual(violations.first { $0.claimID == expense.id }?.calledAs, .income)
    }

    // 第 201 轮：同额场景不误伤——"收入 ¥500，支出 ¥500" 里同一个字面在别处有它自己的标签。
    func testSameAmountInBothRolesIsNotFlagged() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_income_minor":50000,"month_expense_minor":50000}"#),
        ]))
        let rendered = "收入 ¥500，支出 ¥500"
        XCTAssertEqual(ClaimConsistencyChecker.violations(in: rendered, claims: claims(annotated)), [])
    }

    // 第 202 轮：分句边界——前一个分句的标签不会污染后一个数值；无标签的数值不硬判。
    func testClauseBoundaryShieldsLabels() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_expense_minor":80000,"liquid_minor":500000}"#),
        ]))
        // 余额的 Claim 值前没有标签 → 不判冲突；写出"余额"也不冲突
        XCTAssertEqual(
            ClaimConsistencyChecker.violations(in: "本月支出 ¥800。余额 ¥5,000。", claims: claims(annotated)), []
        )
        // "本月支出 ¥800" 后紧跟的"余额"属于另一个分句，不该把 ¥5,000 判成支出
        XCTAssertEqual(
            ClaimConsistencyChecker.violations(in: "本月支出 ¥800，手头余额 ¥5,000", claims: claims(annotated)), []
        )
        // 说反：把支出的数说成余额
        let swapped = ClaimConsistencyChecker.violations(in: "本月余额 ¥800", claims: claims(annotated))
        XCTAssertEqual(swapped.first?.expected, .expense)
        XCTAssertEqual(swapped.first?.calledAs, .balance)
    }

    // MARK: 端到端（composeAnswer）

    // 第 203 轮：槽位模板正确 → 通过；模型把两个槽位写反 → 整条拒绝（中文原因）。
    func testComposeAnswerRejectsMisattribution() async throws {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_income_minor":200000,"month_expense_minor":150000}"#),
        ]))
        let income = annotated.slots.values.first { $0.path.hasSuffix("month_income_minor") }!
        let expense = annotated.slots.values.first { $0.path.hasSuffix("month_expense_minor") }!

        let good = MockLLMGateway()
        good.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(headline: "本月收入 {{\(income.id)}}，支出 {{\(expense.id)}}", detail: "")
        }
        let ok = try await LLMAgentPlanner(gateway: good, ledgerVersion: 7).composeAnswer(
            question: "这个月怎么样？",
            toolResults: results([(tool: "get_cashflow", output: #"{"month_income_minor":200000,"month_expense_minor":150000}"#)])
        )
        XCTAssertEqual(ok, "本月收入 ¥2,000，支出 ¥1,500")

        let bad = MockLLMGateway()
        bad.register(type: ExplanationResponse.self) { _ in
            // 槽位编号对调：说法把 income 的值放进了"支出"
            ExplanationResponse(headline: "本月支出 {{\(income.id)}}，收入 {{\(expense.id)}}", detail: "")
        }
        do {
            _ = try await LLMAgentPlanner(gateway: bad, ledgerVersion: 7).composeAnswer(
                question: "这个月怎么样？",
                toolResults: results([(tool: "get_cashflow", output: #"{"month_income_minor":200000,"month_expense_minor":150000}"#)])
            )
            XCTFail("归属说反必须整条拒绝")
        } catch {
            let text = String(describing: error)
            XCTAssertTrue(text.contains("归属对不上"), text)
            XCTAssertTrue(text.contains("支出"), text)
            XCTAssertFalse(text.contains("semanticMisattribution"), text)
        }
    }

    // MARK: Runtime 降级保留 toolResults

    private final class ComposeFailsPlanner: AgentPlanner {
        let calls: [ToolCall]
        init(calls: [ToolCall]) { self.calls = calls }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { calls }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
            throw LLMGatewayError.providerUnavailable
        }
    }

    private struct EchoPlanner: AgentPlanner {
        let calls: [ToolCall]
        let answer: String
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { calls }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { answer }
    }

    private func tools() -> [AgentTool] {
        [AgentTool(name: "echo", description: "echo", arguments: ["v"]) { args in
            "{\"v\":\(args["v"] ?? "0")}"
        }]
    }

    // 第 204 轮：作答失败 → 已执行的工具输出仍在（降级不是抹掉事实）。
    func testRuntimeKeepsToolResultsWhenComposeFails() async {
        let outcome = await AgentRuntime.run(
            question: "q", availableTools: tools(),
            planner: ComposeFailsPlanner(calls: [ToolCall(tool: "echo", arguments: ["v": "7"])]),
            checkpointKey: "e1"
        )
        XCTAssertFalse(outcome.turn.usedAI)
        XCTAssertEqual(outcome.turn.toolCalls.count, 1)
        XCTAssertEqual(outcome.turn.toolResults.count, 1, "降级路径仍要留下「拿到什么」")
        XCTAssertEqual(outcome.turn.toolResults.first?.output, "{\"v\":7}")
    }

    // 第 205 轮：防火墙拦截 → 同样保留工具输出（"被拦"的证据链要能复查）。
    func testRuntimeKeepsToolResultsWhenFirewallBlocks() async {
        let outcome = await AgentRuntime.run(
            question: "q", availableTools: tools(),
            planner: EchoPlanner(calls: [ToolCall(tool: "echo", arguments: ["v": "7"])], answer: "结果 999999"),
            checkpointKey: "e2"
        )
        XCTAssertFalse(outcome.turn.usedAI)
        XCTAssertTrue(outcome.turn.fallbackReason?.contains("工具结果之外的数字") == true, outcome.turn.fallbackReason ?? "")
        XCTAssertEqual(outcome.turn.toolResults.count, 1)
    }

    /// 规划永远失败的 planner（**文件/类型层**，不定义在测试函数体内：
    /// 局部类型被 `Task.detached` 闭包捕获时在 Swift 6.3 debug 运行时会触发
    /// "freed pointer was not the last allocation" 中止——CI 实测，与业务代码无关）。
    private struct AlwaysFailingPlanner: AgentPlanner {
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { throw LLMGatewayError.providerUnavailable }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { "" }
    }

    // 第 206 轮：规划失败（还没跑工具）→ toolResults 为空仍是对的；已有的检查点结果会被带出。
    func testRuntimeKeepsResumedResultsWhenPlanningFails() async {
        let store = InMemoryCheckpointStore()
        let saved = ToolResult(call: ToolCall(tool: "echo", arguments: ["v": "1"]), output: "{\"v\":1}", isError: false)
        await store.save(
            AgentCheckpoint(question: "q", phase: .toolExecution, executedCalls: [saved.call], toolResults: [saved]),
            forKey: "e3"
        )
        let outcome = await AgentRuntime.run(
            question: "q", availableTools: tools(), planner: AlwaysFailingPlanner(),
            config: AgentRuntimeConfig(maxTotalSeconds: 5, maxPlanningRetries: 0),
            checkpointKey: "e3", checkpointStore: store
        )
        XCTAssertFalse(outcome.turn.usedAI)
        XCTAssertTrue(outcome.trace.resumed)
        XCTAssertEqual(outcome.turn.toolResults.count, 1, "断点里已有的工具输出不能在降级时丢掉")
    }
}
