import Foundation
import os
import YuzhangShared

// Agent Runtime（规格 205528：Retry / Checkpoint / Cancellation / Lease / 资源上限 / 可观测）。
// 原则：Runtime 不参与金融逻辑——它只管 AgentLoop 的「怎么跑」，不管「算什么」。
// 此前 AgentLoop 是裸跑：无断点、无重试、无时限；本类型把它变成可运营的运行时。

/// 断点：一次 Agentic 运行的进度。可序列化（进程被杀后可恢复）。
public struct AgentCheckpoint: Codable, Sendable, Hashable {
    public let question: String
    public let phase: Phase
    public let executedCalls: [ToolCall]
    /// 已执行的工具**结果**（P1-4）：进程被杀后恢复，不只是"调了什么"，
    /// 连"拿到什么"也能续上——否则恢复后的 answer 无法解释数字来源。
    public let toolResults: [ToolResult]

    public enum Phase: String, Codable, Sendable {
        case planning, toolExecution, composing, done
    }

    public init(
        question: String, phase: Phase, executedCalls: [ToolCall],
        toolResults: [ToolResult] = []
    ) {
        self.question = question
        self.phase = phase
        self.executedCalls = executedCalls
        self.toolResults = toolResults
    }

    /// **向前兼容**：旧检查点没有 `toolResults` 字段 → 解码为空（不是解码失败）。
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        question = try container.decode(String.self, forKey: .question)
        phase = try container.decode(Phase.self, forKey: .phase)
        executedCalls = try container.decode([ToolCall].self, forKey: .executedCalls)
        toolResults = try container.decodeIfPresent([ToolResult].self, forKey: .toolResults) ?? []
    }
}

/// 断点存储（App 可落 SQLite/UserDefaults；测试用内存）。
public protocol AgentCheckpointStore: Sendable {
    func save(_ checkpoint: AgentCheckpoint, forKey key: String) async
    func load(forKey key: String) async -> AgentCheckpoint?
    func clear(forKey key: String) async
}

/// 内存实现（App 内也可用；进程死则丢——落盘实现留给 App 层）。
public final class InMemoryCheckpointStore: AgentCheckpointStore, @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String: AgentCheckpoint] = [:]
    public init() {}
    public func save(_ checkpoint: AgentCheckpoint, forKey key: String) async {
        lock.withLock { storage[key] = checkpoint }
    }
    public func load(forKey key: String) async -> AgentCheckpoint? {
        lock.withLock { storage[key] }
    }
    public func clear(forKey key: String) async {
        _ = lock.withLock { storage.removeValue(forKey: key) }   // removeValue 返回被移除的值
    }
}

/// **落盘**断点存储（P1-4：检查点必须有持久化语义）。
///
/// 为什么内存实现不够：断点的**全部意义**就是"进程被杀之后还能接着跑"。
/// `InMemoryCheckpointStore` 在进程死的那一刻把断点一起带走，于是"恢复"永远是从零开始——
/// 看起来很健壮，实际一条都没恢复过。
///
/// 实现要点：
///   · 一个 key 一个文件（JSON），路径做 base64url 编码避免路径注入/非法字符；
///   · 写入用 `.atomic`（先写临时文件再 rename）——半写文件解不开，等于断点丢失；
///   · 读不出来（损坏/半写/格式变了）→ 当作没有断点，**不抛错**：恢复是尽力而为，
///     不能因为一条坏断点让整个问答失败；
///   · TTL 过期 → 删除并当作没有（旧断点比没有断点更危险：它描述的是已过时的进度）。
public final class FileAgentCheckpointStore: AgentCheckpointStore, @unchecked Sendable {
    private let directory: URL
    private let ttlSeconds: TimeInterval
    private let now: @Sendable () -> Date

    public init(
        directory: URL,
        ttlSeconds: TimeInterval = 600,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.ttlSeconds = ttlSeconds
        self.now = now
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    public func save(_ checkpoint: AgentCheckpoint, forKey key: String) async {
        guard let url = fileURL(for: key) else { return }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(Stored(checkpoint: checkpoint, savedAt: now())) else { return }
        // .atomic：要么旧文件、要么新文件，不会出现"半个 JSON"。
        // 检查点是恢复优化：写失败只是这次不能断点续跑，不影响正确性——但要留痕。
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            YuzhangLog.warning("Agent 检查点写入失败（本次中断后需重跑）：\(error)")
        }
    }

    public func load(forKey key: String) async -> AgentCheckpoint? {
        guard let url = fileURL(for: key),
              let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let stored = try? decoder.decode(Stored.self, from: data) else {
            // 解不开 = 损坏或半写：删掉并当作没有，避免每次加载都重试同一个坏文件。
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        if now().timeIntervalSince(stored.savedAt) > ttlSeconds {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        return stored.checkpoint
    }

    public func clear(forKey key: String) async {
        guard let url = fileURL(for: key) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    /// 清理所有过期断点（启动时调用一次即可；失败不影响主链路）。
    /// **清空全部断点**（隐私：用户点"清空本地数据"时必须连它一起清）。
    /// 断点里现在带着工具输出（P1-4），那里面是金额——不能只清账本。
    /// 返回删除的文件数（用于如实汇报"清掉了什么"）。
    @discardableResult
    public func clearAll() -> Int {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return 0 }
        var removed = 0
        for url in urls where url.pathExtension == "json" {
            if (try? FileManager.default.removeItem(at: url)) != nil { removed += 1 }
        }
        return removed
    }

    public func purgeExpired() {
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: nil
        ) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for url in urls where url.pathExtension == "json" {
            guard let data = try? Data(contentsOf: url),
                  let stored = try? decoder.decode(Stored.self, from: data) else {
                try? FileManager.default.removeItem(at: url)
                continue
            }
            if now().timeIntervalSince(stored.savedAt) > ttlSeconds {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    private struct Stored: Codable {
        let checkpoint: AgentCheckpoint
        let savedAt: Date
    }

    private func fileURL(for key: String) -> URL? {
        guard !key.isEmpty else { return nil }
        let encoded = Data(key.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return directory.appendingPathComponent(encoded + ".json")
    }
}

/// 取消令牌（App 侧可绑定场景生命周期）。
public final class CancellationToken: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: false)
    public init() {}
    public func cancel() { state.withLock { $0 = true } }
    public var isCancelled: Bool { state.withLock { $0 } }
}

public struct AgentRuntimeConfig: Sendable {
    /// 整次运行的租期（Lease）：超时即降级到确定性路径（INV-18）。
    public var maxTotalSeconds: Double = 30
    /// 规划阶段的重试次数（LLM 瞬时故障；工具执行是确定性的，不需要重试）。
    public var maxPlanningRetries: Int = 2
    /// 断点有效期（秒）：过旧断点视为失效，重新规划。
    public var checkpointTTLSeconds: Double = 600
    /// **单次 LLM 调用的硬超时**（秒）。
    /// 为什么必须有它：租期只在步骤之间检查，无法打断"正在进行的"调用——
    /// 一次卡住的请求就能把整轮拖到用户失去耐心（实测踩到：审计链里长期停在 running）。
    public var perCallTimeoutSeconds: Double = 8

    public init(
        maxTotalSeconds: Double = 30, maxPlanningRetries: Int = 2,
        checkpointTTLSeconds: Double = 600, perCallTimeoutSeconds: Double = 8
    ) {
        self.maxTotalSeconds = maxTotalSeconds
        self.maxPlanningRetries = maxPlanningRetries
        self.checkpointTTLSeconds = checkpointTTLSeconds
        self.perCallTimeoutSeconds = perCallTimeoutSeconds
    }
}

/// 一次运行的运行时观测（Observability；UI/审计可展示）。
public struct AgentRuntimeTrace: Sendable {
    public let resumed: Bool
    public let planningRetries: Int
    public let elapsedSeconds: Double
    public let degradedReason: String?
    /// 多轮编排（AgentOrchestrator）实际跑了几轮；单轮路径恒为 1。
    public let rounds: Int

    public init(resumed: Bool, planningRetries: Int, elapsedSeconds: Double, degradedReason: String?, rounds: Int = 1) {
        self.resumed = resumed
        self.planningRetries = planningRetries
        self.elapsedSeconds = elapsedSeconds
        self.degradedReason = degradedReason
        self.rounds = rounds
    }
}

/// 运行时执行结果：AgentTurn + 观测。
public struct AgentRunOutcome: Sendable {
    public let turn: AgentTurn
    public let trace: AgentRuntimeTrace

    public init(turn: AgentTurn, trace: AgentRuntimeTrace) {
        self.turn = turn
        self.trace = trace
    }
}

/// 瞬时故障判定：只有这类错误值得重试（结构性错误重试只会重复失败）。
public enum AgentRuntime {
    /// 竞速超时：调用与计时器赛跑，超时抛 `TimedOut`（并取消调用任务）。
    public struct TimedOut: Error, Equatable {}

    /// 真·超时：到点**立即**返回 `TimedOut`，不等待业务任务。
    ///
    /// 为什么不能用 TaskGroup 竞争（旧实现）：`cancelAll()` 只是**请求**协作式取消，
    /// group 作用域退出前仍要等所有子任务结束——底层请求不响应取消时，
    /// "8 秒超时"实际要到业务任务自然结束才返回（Apple 文档明确此行为，审计抓到）。
    ///
    /// 现实现：业务跑在**非结构化孤儿任务**里；调用方轮询其完成状态，
    /// 超时即 cancel 孤儿并立刻抛 `TimedOut`（孤儿若仍不响应取消，在后台自然结束，
    /// 其结果被丢弃——URLSession 自身的超时会兜底回收连接）。
    public static func withTimeout<T: Sendable>(
        _ seconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let box = TimeoutResultBox<T>()
        let work = Task.detached(priority: .userInitiated) {
            do { box.set(.success(try await operation())) }
            catch { box.set(.failure(error)) }
        }
        defer { work.cancel() }   // 返回后尽快回收孤儿
        let deadline = Date().addingTimeInterval(seconds)
        // 轮询间隔 50ms：相对 8s 预算足够精细，CPU 开销可忽略。
        let pollNanos = UInt64(50_000_000)
        while Date() < deadline {
            if let result = box.get() {
                switch result {
                case .success(let value): return value
                case .failure(let error): throw error
                }
            }
            try? await Task.sleep(nanoseconds: pollNanos)
        }
        work.cancel()
        throw TimedOut()
    }

    /// 只有"再试一次有意义"的错误才重试。
    ///
    /// · `providerUnavailable`（网络/5xx/超时）→ 值得重试。
    /// · `malformedResponse`（信封坏掉、content 为空/被截断）→ **也值得重试一次**：
    ///   这是随机的传输/截断问题，重试常常就好了。此前它被并进 `.refusal`
    ///   （"模型拒绝回答"）而**永不重试**，用户只看到"AI 没回答"。
    /// · `refusal`（模型明确拒绝）→ 重试不会有用的。
    /// · `schemaViolation`（模型给了内容、但结构不符我们的 schema）→ 同一提示重试
    ///   通常还是不符；而且如果是**我们的** schema bug，重试只是浪费一次调用。
    ///   所以按"不可重试"处理，如实降级。
    public static func isTransient(_ error: Error) -> Bool {
        guard let gatewayError = error as? LLMGatewayError else { return false }
        // 统一口径走 `LLMGatewayError.isRetryable`（状态码决定 429/5xx 可重试，
        // 401/403/404 不可）——两处各写一份早晚会分叉。
        return gatewayError.isRetryable
    }

    public static func run(
        question: String,
        availableTools: [AgentTool],
        planner: AgentPlanner,
        config: AgentRuntimeConfig = AgentRuntimeConfig(),
        checkpointKey: String,
        checkpointStore: (any AgentCheckpointStore)? = nil,
        cancellation: CancellationToken? = nil,
        clock: YuzhangClock = SystemClock(),
        sleeper: @escaping @Sendable (Double) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) async -> AgentRunOutcome {
        let startedAt = clock.now()
        let deadline = startedAt.addingTimeInterval(config.maxTotalSeconds)
        func deadlineExceeded() -> Bool { clock.now() >= deadline }

        // 0) 断点恢复：同问题的既有进度（未过期）可以续跑
        var resumed = false
        var executedCalls: [ToolCall] = []
        var resumedToolResults: [ToolResult] = []
        // **先把 results 声明在降级出口之前**（审计 P2-1 修复）：降级路径（取消/超时/
        // 规划失败/作答失败/防火墙拦截）此前把 toolResults 写成 `[]`——已经跑过的工具
        // 输出（用户在"它做了什么"里看到的证据）被整条丢掉，留下的只是"调了什么"。
        // 降级 = 换一条回答路径，**不是**抹掉已经发生的事实。
        var results: [ToolResult] = []
        func checkCancellation(_ reason: String) -> AgentRunOutcome? {
            if cancellation?.isCancelled == true {
                return AgentRunOutcome(
                    turn: AgentTurn(answer: "", toolCalls: executedCalls, toolResults: results,
                                    usedAI: false, fallbackReason: reason),
                    trace: AgentRuntimeTrace(resumed: resumed, planningRetries: 0,
                                             elapsedSeconds: clock.now().timeIntervalSince(startedAt),
                                             degradedReason: reason)
                )
            }
            return nil
        }
        if let store = checkpointStore,
           let checkpoint = await store.load(forKey: checkpointKey),
           checkpoint.question == question,
           checkpoint.phase != .done {
            executedCalls = checkpoint.executedCalls
            // 检查点里若有上次的真实输出，续跑时直接复用（P1-4）
            resumedToolResults = checkpoint.toolResults
            resumed = !executedCalls.isEmpty
            // 续跑拿到的真实输出先放进 results：即便下一步规划就失败（降级），
            // 上次已经发生的工具输出也不能丢（审计 P2-1）。
            results = resumedToolResults
        }

        // 1) 规划（带重试与取消/时限检查）
        var retries = 0
        let plannedCalls: [ToolCall]
        while true {
            if let outcome = checkCancellation("已取消") {
                return outcome
            }
            if deadlineExceeded() {
                return AgentRunOutcome(
                    turn: AgentTurn(answer: "", toolCalls: executedCalls, toolResults: results, usedAI: false,
                                    fallbackReason: "运行时限 \(Int(config.maxTotalSeconds))s 已到，降级为确定性回答"),
                    trace: AgentRuntimeTrace(resumed: resumed, planningRetries: retries,
                                             elapsedSeconds: clock.now().timeIntervalSince(startedAt),
                                             degradedReason: "deadline")
                )
            }
            do {
                plannedCalls = try await withTimeout(config.perCallTimeoutSeconds) {
                    try await planner.planTools(question: question, availableTools: availableTools)
                }
                break
            } catch {
                if AgentRuntime.isTransient(error), retries < config.maxPlanningRetries {
                    retries += 1
                    await sleeper(Double(retries) * 0.5)   // 线性退避
                    continue
                }
                await checkpointStore?.clear(forKey: checkpointKey)
                return AgentRunOutcome(
                    turn: AgentTurn(answer: "", toolCalls: executedCalls, toolResults: results, usedAI: false,
                                    fallbackReason: "规划失败：\(error)"),
                    trace: AgentRuntimeTrace(resumed: resumed, planningRetries: retries,
                                             elapsedSeconds: clock.now().timeIntervalSince(startedAt),
                                             degradedReason: "planning failed")
                )
            }
        }
        await checkpointStore?.save(
            AgentCheckpoint(question: question, phase: .toolExecution, executedCalls: executedCalls),
            forKey: checkpointKey
        )

        // 2) 工具执行：确定性、可重入——已执行过的调用跳过（断点续跑语义）
        // 续跑时检查点里的结果已在恢复阶段预填（results），这里不再重设。
        for call in plannedCalls.prefix(AgentLoop.maxToolCalls) {
            if let outcome = checkCancellation("已取消") { return outcome }
            if executedCalls.contains(call) {
                // 断点续跑：**优先复用检查点里的真实输出**（P1-4）——
                // 工具可能是非纯的（读库/依赖当前时间），重跑得到的未必是上次那一份。
                // `results` 已从检查点预填，这里避免重复追加。
                if results.contains(where: { $0.call == call }) { continue }
                if let saved = resumedToolResults.first(where: { $0.call == call }) {
                    results.append(saved)
                } else if let tool = availableTools.first(where: { $0.name == call.tool }) {
                    results.append(ToolResult(call: call, output: tool.handler(call.arguments), isError: false))
                }
                continue
            }
            guard let tool = availableTools.first(where: { $0.name == call.tool }) else {
                results.append(ToolResult(call: call, output: "{\"error\":\"unknown tool\"}", isError: true))
                continue
            }
            results.append(ToolResult(call: call, output: tool.handler(call.arguments), isError: false))
            executedCalls.append(call)
            await checkpointStore?.save(
                AgentCheckpoint(
                    question: question, phase: .toolExecution,
                    executedCalls: executedCalls, toolResults: results
                ),
                forKey: checkpointKey
            )
            if deadlineExceeded() {
                return AgentRunOutcome(
                    turn: AgentTurn(answer: "", toolCalls: executedCalls, toolResults: results, usedAI: false,
                                    fallbackReason: "工具执行阶段超出时限，降级为确定性回答"),
                    trace: AgentRuntimeTrace(resumed: resumed, planningRetries: retries,
                                             elapsedSeconds: clock.now().timeIntervalSince(startedAt),
                                             degradedReason: "deadline")
                )
            }
        }

        // 3) 综合作答
        if let outcome = checkCancellation("已取消") { return outcome }
        let composed: String
        let toolResultsForCompose = results   // 不可变副本（避免可变变量被 @Sendable 闭包捕获）
        do {
            composed = try await withTimeout(config.perCallTimeoutSeconds) {
                try await planner.composeAnswer(question: question, toolResults: toolResultsForCompose)
            }
        } catch {
            await checkpointStore?.clear(forKey: checkpointKey)
            return AgentRunOutcome(
                turn: AgentTurn(answer: "", toolCalls: executedCalls, toolResults: results, usedAI: false,
                                fallbackReason: "作答失败：\(error)"),
                trace: AgentRuntimeTrace(resumed: resumed, planningRetries: retries,
                                         elapsedSeconds: clock.now().timeIntervalSince(startedAt),
                                         degradedReason: "composing failed")
            )
        }

        // 4) 数字防火墙
        let allowed = NumericFirewall.allowedNumbers(toolOutputs: results.filter { !$0.isError }.map(\.output))
        guard !NumericFirewall.introducesNewNumbers(composed, allowed: allowed) else {
            await checkpointStore?.clear(forKey: checkpointKey)
            return AgentRunOutcome(
                turn: AgentTurn(answer: "", toolCalls: executedCalls, toolResults: results, usedAI: false,
                                fallbackReason: "回答包含工具结果之外的数字（已拦截）"),
                trace: AgentRuntimeTrace(resumed: resumed, planningRetries: retries,
                                         elapsedSeconds: clock.now().timeIntervalSince(startedAt),
                                         degradedReason: "firewall")
            )
        }

        await checkpointStore?.save(
            AgentCheckpoint(
                question: question, phase: .done,
                executedCalls: executedCalls, toolResults: results
            ),
            forKey: checkpointKey
        )
        return AgentRunOutcome(
            turn: AgentTurn(answer: composed, toolCalls: executedCalls, toolResults: results,
                            usedAI: true, fallbackReason: nil),
            trace: AgentRuntimeTrace(resumed: resumed, planningRetries: retries,
                                     elapsedSeconds: clock.now().timeIntervalSince(startedAt),
                                     degradedReason: nil)
        )
    }
}


/// withTimeout 的完成盒：业务任务写、调用方轮询读（不 await 孤儿任务）。
/// 嵌在泛型函数里的类会被编译器拒绝——必须是文件层泛型类型。
private final class TimeoutResultBox<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<T, Error>?
    func set(_ result: Result<T, Error>) {
        lock.lock(); stored = result; lock.unlock()
    }
    func get() -> Result<T, Error>? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}
