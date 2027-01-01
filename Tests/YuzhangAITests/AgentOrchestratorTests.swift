import XCTest
import os
import YuzhangShared
@testable import YuzhangAI

/// 审计 P2-2「有边界的多轮 Agent Loop / 统一 Orchestrator」。
///
/// 旧 AgentRuntime 是一次性规划（plan → 执行 → 作答）。本类型测的是**多轮**：
/// 拿到第一轮证据后模型可以再决定补查；每轮有目标、有预算、有检查点；
/// 未注册的工具 / 未声明的参数 / 重复调用都被挡下；到点或取消如实降级但证据不丢。
final class AgentOrchestratorTests: XCTestCase {
    private final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var value = 0
        func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
        var count: Int { lock.lock(); defer { lock.unlock() }; return value }
    }

    private func tools(_ counter: Counter? = nil) -> [AgentTool] {
        [
            AgentTool(name: "first", description: "第一轮工具", arguments: ["k"]) { args in
                _ = counter?.next()
                return "{\"k\":\(args["k"] ?? "0")}"
            },
            AgentTool(name: "second", description: "第二轮工具", arguments: ["v"]) { args in
                "{\"v\":\(args["v"] ?? "0")}"
            },
            AgentTool(name: "third", description: "第三轮工具", arguments: []) { _ in "{\"t\":3}" },
        ]
    }

    /// 只有一轮规划能力的旧式 planner（协议不变，orchestrator 就只跑一轮）。
    private final class SingleRoundPlanner: AgentPlanner {
        let calls: [ToolCall]
        let answer: String
        init(calls: [ToolCall], answer: String) { self.calls = calls; self.answer = answer }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { calls }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
            answer.isEmpty ? "收到 \(toolResults.count) 份工具结果" : answer
        }
    }

    /// 多轮 planner：第一轮 planTools；之后每轮返回 rounds 里预置的 calls（越界返回空 = 够了）。
    private final class MultiPlanner: MultiRoundAgentPlanner {
        let firstCalls: [ToolCall]
        let laterCalls: [[ToolCall]]
        let answer: String
        private let state = OSAllocatedUnfairLock(initialState: (rounds: 0, seenEvidence: [[ToolResult]]()))
        init(first: [ToolCall], later: [[ToolCall]], answer: String = "") {
            self.firstCalls = first
            self.laterCalls = later
            self.answer = answer
        }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { firstCalls }
        func nextRound(
            question: String, evidence: [ToolResult], availableTools: [AgentTool], round: Int, remainingCalls: Int
        ) async throws -> [ToolCall] {
            state.withLock { $0.rounds += 1; $0.seenEvidence.append(evidence) }
            let idx = round - 1
            guard idx < laterCalls.count else { return [] }
            return Array(laterCalls[idx].prefix(remainingCalls))
        }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
            answer.isEmpty ? "收到 \(toolResults.count) 份工具结果" : answer
        }
        var roundsSeen: Int { state.withLock { $0.rounds } }
        var evidences: [[ToolResult]] { state.withLock { $0.seenEvidence } }
    }

    private final class FailingComposePlanner: AgentPlanner {
        let calls: [ToolCall]
        init(calls: [ToolCall]) { self.calls = calls }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { calls }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String {
            throw LLMGatewayError.providerUnavailable
        }
    }

    private final class FlakyFirstPlanner: AgentPlanner {
        private let state = OSAllocatedUnfairLock(initialState: 0)
        let calls: [ToolCall]
        init(calls: [ToolCall]) { self.calls = calls }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
            let n = state.withLock { $0 += 1; return $0 }
            if n == 1 { throw LLMGatewayError.providerUnavailable }
            return calls
        }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { "ok \(toolResults.count)" }
    }

    // 第 207 轮（核心）：两轮调查——第二轮能看到第一轮的证据，最终作答拿到全部证据。
    func testMultiRoundSecondRoundSeesFirstRoundEvidence() async {
        let planner = MultiPlanner(
            first: [ToolCall(tool: "first", arguments: ["k": "1"])],
            later: [[ToolCall(tool: "second", arguments: ["v": "2"])]]
        )
        let outcome = await AgentOrchestrator.run(
            question: "明年能买车吗", availableTools: tools(), planner: planner, checkpointKey: "m1"
        )
        XCTAssertTrue(outcome.turn.usedAI)
        XCTAssertEqual(outcome.turn.toolCalls.map(\.tool), ["first", "second"])
        XCTAssertEqual(outcome.turn.toolResults.map(\.output), ["{\"k\":1}", "{\"v\":2}"])
        XCTAssertEqual(outcome.trace.rounds, 2)
        XCTAssertEqual(outcome.stopReason, .evidenceSatisfied, "第二轮的 nextRound 返回空 → 证据够了")
        XCTAssertEqual(outcome.rounds.count, 2)
        XCTAssertEqual(outcome.rounds[0].round, 0)
        XCTAssertTrue(outcome.rounds[0].goal.contains("初步调查"), outcome.rounds[0].goal)
        XCTAssertTrue(outcome.rounds[1].goal.contains("补充调查"), outcome.rounds[1].goal)
        XCTAssertEqual(planner.evidences.first?.count, 1, "第二轮规划看到的证据里应有第一轮输出")
        XCTAssertEqual(planner.evidences.first?.first?.output, "{\"k\":1}")
    }

    // 第 208 轮：单轮 planner（未实现多轮协议）→ 跑一轮就停，标记 singleRoundPlanner。
    func testSingleRoundPlannerStopsAfterOneRound() async {
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(),
            planner: SingleRoundPlanner(calls: [ToolCall(tool: "first", arguments: ["k": "1"])], answer: ""),
            checkpointKey: "m2"
        )
        XCTAssertTrue(outcome.turn.usedAI)
        XCTAssertEqual(outcome.trace.rounds, 1)
        XCTAssertEqual(outcome.stopReason, .singleRoundPlanner)
        XCTAssertEqual(outcome.turn.toolResults.count, 1)
    }

    // 第 209 轮：轮数预算——模型一直想再查，到 maxRounds 必须停，不能无限循环。
    func testMaxRoundsBudgetStopsRunawayPlanner() async {
        let planner = MultiPlanner(
            first: [ToolCall(tool: "first", arguments: ["k": "1"])],
            later: [[ToolCall(tool: "second", arguments: ["v": "2"])], [ToolCall(tool: "third")], [ToolCall(tool: "third")]]
        )
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(), planner: planner,
            config: AgentOrchestratorConfig(maxRounds: 2, maxToolCalls: 10, perRoundMaxCalls: 4, maxElapsedSeconds: 20),
            checkpointKey: "m3"
        )
        XCTAssertEqual(outcome.trace.rounds, 2)
        XCTAssertEqual(outcome.stopReason, .maxRounds)
        XCTAssertEqual(outcome.turn.toolCalls.map(\.tool), ["first", "second"])
        XCTAssertEqual(planner.roundsSeen, 1, "只有第二轮问了 nextRound——第三轮不存在")
    }

    // 第 210 轮：工具调用总预算——超过 maxToolCalls 的调用不执行，并如实标 maxToolCalls。
    func testMaxToolCallsBudget() async {
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(),
            planner: SingleRoundPlanner(
                calls: [ToolCall(tool: "first", arguments: ["k": "1"]), ToolCall(tool: "second", arguments: ["v": "2"]), ToolCall(tool: "third")],
                answer: ""
            ),
            config: AgentOrchestratorConfig(maxRounds: 1, maxToolCalls: 1, perRoundMaxCalls: 4),
            checkpointKey: "m4"
        )
        XCTAssertEqual(outcome.turn.toolCalls.count, 1, "预算 1 个调用")
        XCTAssertEqual(outcome.stopReason, .maxToolCalls)
    }

    // 第 211 轮：校验——未注册工具 / 未声明的参数 / 重复调用都被挡下；合法调用照常执行。
    func testValidationBlocksUnknownToolsUndeclaredArgsAndDuplicates() async {
        let counter = Counter()
        let planner = MultiPlanner(
            first: [
                ToolCall(tool: "first", arguments: ["k": "1"]),
                ToolCall(tool: "first", arguments: ["k": "1"]),            // 重复
                ToolCall(tool: "ghost"),                                   // 未注册
                ToolCall(tool: "second", arguments: ["evil": "1"]),        // 未声明参数
                ToolCall(tool: "second", arguments: ["v": "9"]),           // 合法
            ],
            later: []
        )
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(counter), planner: planner, checkpointKey: "m5"
        )
        XCTAssertEqual(outcome.turn.toolCalls.map(\.tool), ["first", "second"], "只执行合法且不重复的调用")
        XCTAssertEqual(counter.count, 1, "重复调用不能再跑一次（有副作用的工具会出问题）")
        let round0 = outcome.rounds[0]
        XCTAssertEqual(round0.skipped.map(\.why).contains("已调用过"), true, "\(round0.skipped.map(\.why))")
        XCTAssertTrue(round0.skipped.contains { $0.why.contains("未注册") })
        XCTAssertTrue(round0.skipped.contains { $0.why.contains("evil") }, "\(round0.skipped.map(\.why))")
        XCTAssertTrue(outcome.turn.toolResults.contains { $0.isError && $0.output.contains("unknown tool") })
        XCTAssertTrue(outcome.turn.toolResults.contains { $0.isError && $0.output.contains("invalid arguments") })
    }

    // 第 212 轮：每轮落检查点——进程中途死掉后，已拿到的证据能从检查点恢复。
    func testCheckpointIsSavedPerRound() async {
        let store = InMemoryCheckpointStore()
        let planner = MultiPlanner(
            first: [ToolCall(tool: "first", arguments: ["k": "1"])],
            later: [[ToolCall(tool: "second", arguments: ["v": "2"])]]
        )
        _ = await AgentOrchestrator.run(
            question: "q", availableTools: tools(), planner: planner,
            checkpointKey: "m6", checkpointStore: store
        )
        let done = await store.load(forKey: "m6")
        XCTAssertEqual(done?.phase, .done)
        XCTAssertEqual(done?.toolResults.count, 2)
        XCTAssertEqual(done?.executedCalls.count, 2)

        // 中途被取消（取消发生在第二轮之前）→ 检查点里已有第一轮证据
        let token = CancellationToken()
        let stopAfterFirst = CancellingAfterFirstPlanner(token: token)
        let store2 = InMemoryCheckpointStore()
        let cancelled = await AgentOrchestrator.run(
            question: "q", availableTools: tools(), planner: stopAfterFirst,
            checkpointKey: "m7", checkpointStore: store2, cancellation: token
        )
        XCTAssertEqual(cancelled.stopReason, .cancelled)
        let mid = await store2.load(forKey: "m7")
        XCTAssertEqual(mid?.phase, .toolExecution, "取消发生在两轮之间 → 检查点仍在 toolExecution")
        XCTAssertEqual(mid?.toolResults.count, 1, "第一轮的证据要在检查点里")
        XCTAssertEqual(cancelled.turn.toolResults.count, 1, "降级也要保留已拿到的证据")
    }

    /// 第一轮跑完、准备问第二轮时把令牌取消。
    private final class CancellingAfterFirstPlanner: MultiRoundAgentPlanner {
        let token: CancellationToken
        init(token: CancellationToken) { self.token = token }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
            [ToolCall(tool: "first", arguments: ["k": "1"])]
        }
        func nextRound(
            question: String, evidence: [ToolResult], availableTools: [AgentTool], round: Int, remainingCalls: Int
        ) async throws -> [ToolCall] {
            token.cancel()
            return [ToolCall(tool: "second", arguments: ["v": "2"])]
        }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { "x" }
    }

    // 第 213 轮：时限——已经拿到证据后超时，证据仍在（不是抹掉）。
    func testDeadlineKeepsEvidenceAndDegradesHonestly() async {
        // 时钟：每次 now() 前进 100 秒 → 第一轮刚开始就过期限。
        let ticking = TickingClock(step: 100)
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(),
            planner: SingleRoundPlanner(calls: [ToolCall(tool: "first", arguments: ["k": "1"])], answer: ""),
            config: AgentOrchestratorConfig(maxRounds: 2, maxElapsedSeconds: 10),
            checkpointKey: "m8", clock: ticking
        )
        XCTAssertFalse(outcome.turn.usedAI)
        XCTAssertEqual(outcome.stopReason, .deadline)
        XCTAssertTrue(outcome.turn.fallbackReason?.contains("运行时限") == true, outcome.turn.fallbackReason ?? "")
        XCTAssertNotNil(outcome.trace.degradedReason)
    }

    private struct TickingClock: YuzhangClock {
        let step: Double
        func now() -> Date {
            // 每次读时间都往前走：确定性模拟"时间在流走"。
            let count = counter.next()
            return Date(timeIntervalSince1970: 1_770_000_000 + Double(count) * step)
        }
    }

    // 第 214 轮：规划瞬时故障 → 重试一次成功，trace 记下重试次数。
    func testTransientPlanningFailureIsRetried() async {
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(),
            planner: FlakyFirstPlanner(calls: [ToolCall(tool: "first", arguments: ["k": "1"])]),
            config: AgentOrchestratorConfig(maxPlanningRetries: 1),
            checkpointKey: "m9", sleeper: { _ in }
        )
        XCTAssertTrue(outcome.turn.usedAI)
        XCTAssertEqual(outcome.trace.planningRetries, 1)
        XCTAssertEqual(outcome.turn.toolResults.count, 1)
    }

    // 第 215 轮：作答失败 / 防火墙拦截 → 降级但保留证据（与 P2-1 的 runtime 修复同一纪律）。
    func testComposeFailureAndFirewallKeepEvidence() async {
        let failed = await AgentOrchestrator.run(
            question: "q", availableTools: tools(),
            planner: FailingComposePlanner(calls: [ToolCall(tool: "first", arguments: ["k": "1"])]),
            checkpointKey: "m10"
        )
        XCTAssertFalse(failed.turn.usedAI)
        XCTAssertEqual(failed.stopReason, .composeFailed)
        XCTAssertEqual(failed.turn.toolResults.count, 1)

        let blocked = await AgentOrchestrator.run(
            question: "q", availableTools: tools(),
            planner: SingleRoundPlanner(calls: [ToolCall(tool: "first", arguments: ["k": "1"])], answer: "结果是 999999"),
            checkpointKey: "m11"
        )
        XCTAssertFalse(blocked.turn.usedAI)
        XCTAssertEqual(blocked.stopReason, .firewall)
        XCTAssertEqual(blocked.turn.toolResults.count, 1)
    }

    // 第 216 轮：预取消的令牌 → 立刻停，不调用规划器。
    func testPreCancelledTokenStopsImmediately() async {
        let token = CancellationToken()
        token.cancel()
        let planner = MultiPlanner(first: [ToolCall(tool: "first", arguments: ["k": "1"])], later: [])
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(), planner: planner,
            checkpointKey: "m12", cancellation: token
        )
        XCTAssertEqual(outcome.stopReason, .cancelled)
        XCTAssertFalse(outcome.turn.usedAI)
        XCTAssertEqual(outcome.turn.toolResults.count, 0)
        XCTAssertEqual(planner.roundsSeen, 0, "预取消时不应再向模型要规划")
    }

    // 第 217 轮：第一轮没有任何有效工具 → 如实降级（与老运行时一致）。
    func testNoValidToolsDegrades() async {
        let outcome = await AgentOrchestrator.run(
            question: "q", availableTools: tools(),
            planner: SingleRoundPlanner(calls: [ToolCall(tool: "ghost")], answer: ""),
            checkpointKey: "m13"
        )
        XCTAssertFalse(outcome.turn.usedAI)
        XCTAssertEqual(outcome.stopReason, .noValidTools)
        XCTAssertEqual(outcome.turn.fallbackReason, "模型未选择任何有效工具")
        XCTAssertTrue(outcome.turn.toolResults.contains { $0.isError }, "未注册工具的错误结果仍留档")
    }
}

/// TickingClock 需要计数；放在文件层因为 struct 里的 static 状态要小心。
private let counter = CounterBox()
private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.lock(); defer { lock.unlock() }; value += 1; return value }
}
