import Foundation
import YuzhangShared

// 审计 P2-2「有边界的多轮 Agent Loop / 统一 Orchestrator」。
//
// 旧路径（AgentRuntime.run）是**一次性规划**：planTools → 执行最多 4 个工具 → 作答。
// 真实问题（"明年能不能买车、同时保住储蓄目标"）往往需要**看一步、再决定下一步**：
// 先查现金流发现缺口，下一轮才去查负债与目标。
//
// 本文件给它一个**有边界**的多轮循环：
//   · 每轮都有明确目标（RoundRecord.goal；第 0 轮 = 初步调查，之后 = 按证据补查）；
//   · 每轮工具调用都要过校验（已注册 + 参数是工具声明的键 + 不重复）——模型不能瞎传参；
//   · 工具输出全部进入证据上下文（下一轮规划与最终作答看的是同一份 evidence）；
//   · 硬预算：最大轮数 / 最大工具调用数 / 墙钟时限 / 单次调用超时；
//   · 每轮后落检查点（可中止、可恢复；恢复时已执行的调用不重跑）；
//   · 只读工具（INV-03）：循环里没有任何写金融真值的通道；
//   · 最终仍过一次数字防火墙 + 语义检查（复用现有口径）。
//
// `AgentRuntime.run` 保留（单轮语义、老测试的契约）；App 路径改用本 Orchestrator。

// MARK: - 多轮规划协议

/// 在拿到第一轮证据后，决定**还要不要**再查（返回空 = 证据够了）。
///
/// 独立于 `AgentPlanner`：老的单轮 planner 无需改动；runtime 用 `as?` 探测。
public protocol MultiRoundAgentPlanner: AgentPlanner {
    func nextRound(
        question: String, evidence: [ToolResult], availableTools: [AgentTool],
        round: Int, remainingCalls: Int
    ) async throws -> [ToolCall]
}

// MARK: - 工具调用校验

public enum ToolCallVerdict: Equatable, Sendable {
    case ok
    case unknownTool
    case undeclaredArgument(String)
    case duplicate
}

public enum ToolCallValidator {
    /// 校验一个模型给出的工具调用：
    ///   · 工具必须在本次注册表里（没注册 = 越权 / 幻觉）；
    ///   · 参数键必须是工具**声明过**的（模型不能塞任意键——那是参数注入）；
    ///   · 与本次运行里已执行过的调用完全相同 → 重复（跳过不重跑）。
    public static func validate(
        _ call: ToolCall, availableTools: [AgentTool], alreadyExecuted: [ToolCall]
    ) -> ToolCallVerdict {
        guard !call.tool.isEmpty, let tool = availableTools.first(where: { $0.name == call.tool }) else {
            return .unknownTool
        }
        let declared = Set(tool.arguments)
        for key in call.arguments.keys where !declared.contains(key) {
            return .undeclaredArgument(key)
        }
        if alreadyExecuted.contains(call) { return .duplicate }
        return .ok
    }
}

// MARK: - 配置

public struct AgentOrchestratorConfig: Sendable {
    /// 最多几轮规划（第 1 轮无证据规划，后续每轮基于证据决定是否补查）。
    public var maxRounds: Int = 3
    /// 整次运行最多执行多少个工具调用。
    public var maxToolCalls: Int = 6
    /// 单轮最多执行多少个调用（防止一轮就把预算吃光）。
    public var perRoundMaxCalls: Int = 4
    /// 整次运行的墙钟时限（秒）：到点降级为确定性回答（INV-18）。
    public var maxElapsedSeconds: Double = 20
    /// 单次 LLM 调用的硬超时（秒）。
    public var perCallTimeoutSeconds: Double = 8
    /// 规划阶段瞬时故障重试次数。
    public var maxPlanningRetries: Int = 1

    public init(
        maxRounds: Int = 3, maxToolCalls: Int = 6, perRoundMaxCalls: Int = 4,
        maxElapsedSeconds: Double = 20, perCallTimeoutSeconds: Double = 8, maxPlanningRetries: Int = 1
    ) {
        self.maxRounds = max(1, maxRounds)
        self.maxToolCalls = max(1, maxToolCalls)
        self.perRoundMaxCalls = max(1, perRoundMaxCalls)
        self.maxElapsedSeconds = maxElapsedSeconds
        self.perCallTimeoutSeconds = perCallTimeoutSeconds
        self.maxPlanningRetries = max(0, maxPlanningRetries)
    }
}

// MARK: - Orchestrator

public enum AgentOrchestrator {
    public enum StopReason: String, Sendable, Equatable {
        /// 模型自己说"证据够了"（或单轮 planner 只做一轮）。
        case evidenceSatisfied
        case singleRoundPlanner
        case maxRounds
        case maxToolCalls
        case deadline
        case cancelled
        case planningFailed
        case noValidTools
        case composeFailed
        case firewall
    }

    /// 一轮的记录（"每轮都有明确目标"+ 做了什么 + 跳过了什么）。
    public struct RoundRecord: Hashable, Sendable {
        public let round: Int
        public let goal: String
        public let executed: [ToolCall]
        public let skipped: [(call: ToolCall, why: String)]
        public let evidenceCount: Int

        public static func == (lhs: RoundRecord, rhs: RoundRecord) -> Bool {
            lhs.round == rhs.round && lhs.goal == rhs.goal && lhs.executed == rhs.executed
                && lhs.evidenceCount == rhs.evidenceCount
        }
        public func hash(into hasher: inout Hasher) {
            hasher.combine(round); hasher.combine(goal); hasher.combine(executed); hasher.combine(evidenceCount)
        }
    }

    public struct Outcome: Sendable {
        public let turn: AgentTurn
        public let trace: AgentRuntimeTrace
        public let rounds: [RoundRecord]
        public let stopReason: StopReason
    }

    public static func run(
        question: String,
        availableTools: [AgentTool],
        planner: AgentPlanner,
        config: AgentOrchestratorConfig = AgentOrchestratorConfig(),
        checkpointKey: String,
        checkpointStore: (any AgentCheckpointStore)? = nil,
        cancellation: CancellationToken? = nil,
        clock: YuzhangClock = SystemClock(),
        sleeper: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) async -> Outcome {
        let startedAt = clock.now()
        let deadline = startedAt.addingTimeInterval(config.maxElapsedSeconds)
        func deadlineExceeded() -> Bool { clock.now() >= deadline }
        func elapsed() -> Double { clock.now().timeIntervalSince(startedAt) }

        var resumed = false
        var executedCalls: [ToolCall] = []
        var results: [ToolResult] = []
        var rounds: [RoundRecord] = []
        var retries = 0

        // 0) 断点恢复：已执行的调用与它们的真实输出都带回来（P1-4）
        if let store = checkpointStore,
           let checkpoint = await store.load(forKey: checkpointKey),
           checkpoint.question == question,
           checkpoint.phase != .done {
            executedCalls = checkpoint.executedCalls
            results = checkpoint.toolResults
            resumed = !executedCalls.isEmpty
        }

        func finish(
            answer: String, calls: [ToolCall], results: [ToolResult], usedAI: Bool,
            fallbackReason: String?, degradedReason: String?, stop: StopReason
        ) -> Outcome {
            Outcome(
                turn: AgentTurn(answer: answer, toolCalls: calls, toolResults: results,
                                usedAI: usedAI, fallbackReason: fallbackReason),
                trace: AgentRuntimeTrace(
                    resumed: resumed, planningRetries: retries, elapsedSeconds: elapsed(),
                    degradedReason: degradedReason, rounds: max(rounds.count, 1)
                ),
                rounds: rounds, stopReason: stop
            )
        }
        func cancelled() -> Bool { cancellation?.isCancelled == true }

        let multi = planner as? MultiRoundAgentPlanner

        // 1) 多轮循环
        var stop: StopReason = .evidenceSatisfied
        var roundIndex = 0
        while roundIndex < config.maxRounds {
            if cancelled() {
                return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                              fallbackReason: "已取消", degradedReason: "cancelled", stop: .cancelled)
            }
            if deadlineExceeded() {
                return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                              fallbackReason: "运行时限 \(Int(config.maxElapsedSeconds))s 已到，降级为确定性回答",
                              degradedReason: "deadline", stop: .deadline)
            }
            let goal = roundIndex == 0
                ? "初步调查：选择回答所需的工具"
                : "基于已有 \(results.count) 份证据补充调查（第 \(roundIndex + 1) 轮）"
            let remainingCalls = max(0, config.maxToolCalls - executedCalls.count)
            if remainingCalls == 0 {
                stop = .maxToolCalls
                break
            }

            // 1a) 本轮规划（第 0 轮用 planTools；之后用 nextRound——单轮 planner 到此为止）
            var calls: [ToolCall] = []
            if roundIndex == 0 {
                var planned = false
                while !planned {
                    do {
                        calls = try await AgentRuntime.withTimeout(config.perCallTimeoutSeconds) {
                            try await planner.planTools(question: question, availableTools: availableTools)
                        }
                        planned = true
                    } catch {
                        if AgentRuntime.isTransient(error), retries < config.maxPlanningRetries {
                            retries += 1
                            await sleeper(Double(retries) * 0.5)
                            continue
                        }
                        await checkpointStore?.clear(forKey: checkpointKey)
                        return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                                      fallbackReason: "规划失败：\(error)", degradedReason: "planning failed",
                                      stop: .planningFailed)
                    }
                }
            } else {
                guard let multi else {
                    stop = .singleRoundPlanner
                    break
                }
                let evidenceSnapshot = results
                let roundSnapshot = roundIndex
                let nextBudget = min(remainingCalls, config.perRoundMaxCalls)
                do {
                    calls = try await AgentRuntime.withTimeout(config.perCallTimeoutSeconds) {
                        try await multi.nextRound(
                            question: question, evidence: evidenceSnapshot, availableTools: availableTools,
                            round: roundSnapshot, remainingCalls: nextBudget
                        )
                    }
                } catch {
                    // 补查轮失败不是致命：已经拿到的证据仍然可以作答。
                    break
                }
                if calls.isEmpty {
                    stop = .evidenceSatisfied
                    break
                }
            }

            // 1b) 校验 + 执行（本轮最多 perRoundMaxCalls，总量受 maxToolCalls 约束）
            var executedThisRound: [ToolCall] = []
            var skippedThisRound: [(call: ToolCall, why: String)] = []
            for call in calls {
                // 单轮执行上限按"真正执行的次数"算：被挡下的非法调用不占预算
                // （否则模型多写几个错调用就能把合法调用挤出预算）。
                if executedThisRound.count >= config.perRoundMaxCalls { break }
                if cancelled() {
                    return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                                  fallbackReason: "已取消", degradedReason: "cancelled", stop: .cancelled)
                }
                if deadlineExceeded() {
                    return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                                  fallbackReason: "工具执行阶段超出时限，降级为确定性回答",
                                  degradedReason: "deadline", stop: .deadline)
                }
                switch ToolCallValidator.validate(call, availableTools: availableTools, alreadyExecuted: executedCalls) {
                case .duplicate:
                    skippedThisRound.append((call, "已调用过"))
                    continue
                case .unknownTool:
                    skippedThisRound.append((call, "未注册的工具"))
                    // 与老运行时一致：记一条错误结果（模型看得到"这个工具不存在"），但不计入 executed
                    results.append(ToolResult(call: call, output: "{\"error\":\"unknown tool\"}", isError: true))
                    continue
                case .undeclaredArgument(let key):
                    skippedThisRound.append((call, "参数 \(key) 不在工具声明里"))
                    results.append(ToolResult(call: call, output: "{\"error\":\"invalid arguments\"}", isError: true))
                    continue
                case .ok:
                    break
                }
                guard let tool = availableTools.first(where: { $0.name == call.tool }) else { continue }
                if executedCalls.count >= config.maxToolCalls {
                    stop = .maxToolCalls
                    break
                }
                let output = tool.handler(call.arguments)
                results.append(ToolResult(call: call, output: output, isError: false))
                executedCalls.append(call)
                executedThisRound.append(call)
                // 每执行一个调用就落一次检查点（进程中途被杀也能恢复到这里）
                await checkpointStore?.save(
                    AgentCheckpoint(question: question, phase: .toolExecution,
                                    executedCalls: executedCalls, toolResults: results),
                    forKey: checkpointKey
                )
                if executedCalls.count >= config.maxToolCalls {
                    stop = .maxToolCalls
                    break
                }
            }
            if executedThisRound.isEmpty, skippedThisRound.isEmpty { break }
            rounds.append(RoundRecord(
                round: roundIndex, goal: goal, executed: executedThisRound,
                skipped: skippedThisRound, evidenceCount: results.count
            ))
            if stop == .maxToolCalls { break }

            // 1c) 第 0 轮什么有效工具都没跑到 → 与老运行时一致：如实降级
            if roundIndex == 0, executedThisRound.isEmpty, executedCalls.isEmpty {
                return finish(answer: "", calls: [], results: results, usedAI: false,
                              fallbackReason: "模型未选择任何有效工具", degradedReason: "no tools",
                              stop: .noValidTools)
            }
            roundIndex += 1
            if roundIndex >= config.maxRounds {
                stop = .maxRounds
            } else if multi == nil {
                stop = .singleRoundPlanner
                break
            }
        }

        // 2) 综合作答（全部证据一起给模型；上下文裁剪由 planner 负责）
        if cancelled() {
            return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                          fallbackReason: "已取消", degradedReason: "cancelled", stop: .cancelled)
        }
        let evidenceForCompose = results
        let composed: String
        do {
            composed = try await AgentRuntime.withTimeout(config.perCallTimeoutSeconds) {
                try await planner.composeAnswer(question: question, toolResults: evidenceForCompose)
            }
        } catch {
            await checkpointStore?.clear(forKey: checkpointKey)
            return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                          fallbackReason: "作答失败：\(error)", degradedReason: "composing failed",
                          stop: .composeFailed)
        }

        // 3) 数字防火墙（集合级）+ 证据语义检查由 planner（LLMAgentPlanner）在渲染时完成
        let allowed = NumericFirewall.allowedNumbers(toolOutputs: results.filter { !$0.isError }.map(\.output))
        guard !NumericFirewall.introducesNewNumbers(composed, allowed: allowed) else {
            await checkpointStore?.clear(forKey: checkpointKey)
            return finish(answer: "", calls: executedCalls, results: results, usedAI: false,
                          fallbackReason: "回答包含工具结果之外的数字（已拦截）",
                          degradedReason: "firewall", stop: .firewall)
        }
        await checkpointStore?.save(
            AgentCheckpoint(question: question, phase: .done, executedCalls: executedCalls, toolResults: results),
            forKey: checkpointKey
        )
        return finish(answer: composed, calls: executedCalls, results: results, usedAI: true,
                      fallbackReason: nil, degradedReason: nil, stop: stop)
    }

}
