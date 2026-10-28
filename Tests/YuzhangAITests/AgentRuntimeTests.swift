import XCTest
import os
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// Agent Runtime：断点续跑 / 规划重试 / 租期（Lease）/ 取消。
/// 原则：Runtime 只管「怎么跑」，不参与金融逻辑。
final class AgentRuntimeTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var reference: Date { calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))! }

    private func registry() -> [AgentTool] {
        let account = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 1_000_000)
        let txs = (1...10).map { day in
            Transaction(accountID: account.id, type: .expense,
                        amount: Money(unchecked: 5_000, currency: cny),
                        occurredAt: reference.addingTimeInterval(-Double(day) * 86_400), source: .manual)
        }
        let sheet = BalanceSheetEngine.sheet(accounts: [account], balances: [:],
                                             monthlyAverageExpenseMinor: 50_000, bufferMinor: nil)
        let snapshot = AgentSnapshot(
            verifiedView: VerifiedLedgerView(
                accounts: [account], transactions: txs, events: [], categories: [],
                beneficiaryTags: [], ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
                integrity: .clean
            ),
            goals: [], recurring: [], incomeModel: nil, forecast: nil,
            profile: nil, sheet: sheet, timeline: nil, bufferMinor: nil,
            reference: reference, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        return AgentTools.registry(for: snapshot)
    }

    private final class ScriptedPlanner: AgentPlanner {
        let calls: [ToolCall]
        let answer: String
        init(calls: [ToolCall], answer: String) { self.calls = calls; self.answer = answer }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] { calls }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { answer }
    }

    /// 前 N 次抛瞬时故障，之后成功。
    private final class FlakyPlanner: AgentPlanner {
        // 运行时的瞬态判定基于 LLMGatewayError：测试必须抛同款错误才是在测重试
        struct Permanent: Error {}
        private let state = OSAllocatedUnfairLock(initialState: (0, 0))
        let failTimes: Int
        let transient: Bool
        let calls: [ToolCall]
        let answer: String
        init(failTimes: Int, transient: Bool, calls: [ToolCall], answer: String) {
            self.failTimes = failTimes; self.transient = transient
            self.calls = calls; self.answer = answer
        }
        func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
            let (count, _) = state.withLock { s -> (Int, Int) in s.0 += 1; return s }
            if count <= failTimes {
                throw transient ? LLMGatewayError.providerUnavailable : Permanent()
            }
            return calls
        }
        func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { answer }
        var attempts: Int { state.withLock { $0.0 } }
    }

    // MARK: 正常路径

    func testRuntimeRunsToCompletionWithTrace() async {
        let store = InMemoryCheckpointStore()
        let outcome = await AgentRuntime.run(
            question: "花了多少", availableTools: registry(),
            planner: ScriptedPlanner(calls: [ToolCall(tool: "get_cashflow")], answer: "支出 ¥500"),
            checkpointKey: "q1", checkpointStore: store
        )
        XCTAssertTrue(outcome.turn.usedAI)
        XCTAssertFalse(outcome.trace.resumed)
        XCTAssertEqual(outcome.trace.planningRetries, 0)
        // 完成后断点应标记 done（供观测/清理）
        let checkpoint = await store.load(forKey: "q1")
        XCTAssertEqual(checkpoint?.phase, .done)
    }

    // MARK: 断点续跑

    func testResumesFromCheckpointSkippingExecutedCalls() async {
        let store = InMemoryCheckpointStore()
        // 预置断点：cashflow 已执行
        let tool = registry().first { $0.name == "get_cashflow" }!
        _ = tool.handler([:])   // 确定性：预先执行一次不影响结果
        await store.save(AgentCheckpoint(
            question: "花了多少", phase: .toolExecution,
            executedCalls: [ToolCall(tool: "get_cashflow")]
        ), forKey: "q2")

        let outcome = await AgentRuntime.run(
            question: "花了多少", availableTools: registry(),
            planner: ScriptedPlanner(calls: [ToolCall(tool: "get_cashflow"), ToolCall(tool: "get_financial_state")],
                                     // 数字必须与工具输出一致：支出 5,000 分=¥50/天×10 天=¥500；净值 1,000,000 分=¥10,000
                                     answer: "支出 ¥500，净值 ¥10,000"),
            checkpointKey: "q2", checkpointStore: store
        )
        XCTAssertTrue(outcome.turn.usedAI)
        XCTAssertTrue(outcome.trace.resumed, "应从断点恢复")
        // 两个调用都在最终轨迹里（cashflow 是复用，financial_state 是新执行）
        XCTAssertEqual(outcome.turn.toolCalls.map(\.tool), ["get_cashflow", "get_financial_state"])
    }

    func testStaleCheckpointForDifferentQuestionIsIgnored() async {
        let store = InMemoryCheckpointStore()
        await store.save(AgentCheckpoint(question: "另一个问题", phase: .toolExecution,
                                         executedCalls: [ToolCall(tool: "get_cashflow")]), forKey: "q3")
        let outcome = await AgentRuntime.run(
            question: "这个问题", availableTools: registry(),
            planner: ScriptedPlanner(calls: [ToolCall(tool: "get_cashflow")], answer: "支出 ¥500"),
            checkpointKey: "q3", checkpointStore: store
        )
        XCTAssertFalse(outcome.trace.resumed, "问题不同的断点不应复用")
    }

    // MARK: 重试

    func testTransientPlanningFailureIsRetried() async {
        let planner = FlakyPlanner(failTimes: 1, transient: true,
                                   calls: [ToolCall(tool: "get_cashflow")], answer: "支出 ¥500")
        let outcome = await AgentRuntime.run(
            question: "花了多少", availableTools: registry(), planner: planner,
            config: AgentRuntimeConfig(maxTotalSeconds: 30, maxPlanningRetries: 2),
            checkpointKey: "q4", checkpointStore: InMemoryCheckpointStore(),
            sleeper: { _ in }   // 测试不等退避
        )
        XCTAssertTrue(outcome.turn.usedAI)
        XCTAssertEqual(outcome.trace.planningRetries, 1, "第一次失败后重试一次成功")
        XCTAssertEqual(planner.attempts, 2)
    }

    func testPermanentFailureIsNotRetried() async {
        let planner = FlakyPlanner(failTimes: 5, transient: false,
                                   calls: [ToolCall(tool: "get_cashflow")], answer: "")
        let outcome = await AgentRuntime.run(
            question: "花了多少", availableTools: registry(), planner: planner,
            config: AgentRuntimeConfig(maxTotalSeconds: 30, maxPlanningRetries: 2),
            checkpointKey: "q5", checkpointStore: InMemoryCheckpointStore(),
            sleeper: { _ in }
        )
        XCTAssertFalse(outcome.turn.usedAI, "结构性错误重试只会重复失败")
        XCTAssertLessThanOrEqual(planner.attempts, 1)
        XCTAssertEqual(outcome.trace.degradedReason, "planning failed")
    }

    // MARK: 租期（Lease）

    func testDeadlineExceededDegradesToFallback() async {
        final class SlowPlanner: AgentPlanner {
            func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
                try? await Task.sleep(for: .seconds(0.3))
                return [ToolCall(tool: "get_cashflow")]
            }
            func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { "支出 ¥500" }
        }
        let outcome = await AgentRuntime.run(
            question: "花了多少", availableTools: registry(), planner: SlowPlanner(),
            config: AgentRuntimeConfig(maxTotalSeconds: 0.1, maxPlanningRetries: 0),
            checkpointKey: "q6", checkpointStore: InMemoryCheckpointStore()
        )
        XCTAssertFalse(outcome.turn.usedAI, "超租期必须降级（INV-18：确定性路径兜底）")
        XCTAssertEqual(outcome.trace.degradedReason, "deadline")
    }

    // MARK: 取消

    func testCancellationStopsRun() async {
        let token = CancellationToken()
        final class SlowPlanner: AgentPlanner {
            func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
                try? await Task.sleep(for: .seconds(0.2))
                return [ToolCall(tool: "get_cashflow")]
            }
            func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { "支出 ¥500" }
        }
        let tools = registry()   // 先在 self 上构建，避免把非 Sendable 的 self 带进 sending 闭包
        let task = Task {
            await AgentRuntime.run(
                question: "花了多少", availableTools: tools, planner: SlowPlanner(),
                checkpointKey: "q7", checkpointStore: InMemoryCheckpointStore(),
                cancellation: token
            )
        }
        try? await Task.sleep(for: .seconds(0.05))
        token.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome.trace.degradedReason, "已取消")
        XCTAssertFalse(outcome.turn.usedAI)
    }
}

extension AgentRuntimeTests {
    /// 硬超时：单次调用卡住时，整轮必须在可控时间内返回并降级（不能把用户拖住）。
    func testPerCallTimeoutBoundsWallClock() async {
        struct HangingPlanner: AgentPlanner {
            func planTools(question: String, availableTools: [AgentTool]) async throws -> [ToolCall] {
                try? await Task.sleep(for: .seconds(30))   // 模拟卡住的请求
                return [ToolCall(tool: "get_cashflow")]
            }
            func composeAnswer(question: String, toolResults: [ToolResult]) async throws -> String { "x" }
        }
        let started = Date()
        let outcome = await AgentRuntime.run(
            question: "花了多少", availableTools: registry(), planner: HangingPlanner(),
            config: AgentRuntimeConfig(maxTotalSeconds: 30, maxPlanningRetries: 0, perCallTimeoutSeconds: 1),
            checkpointKey: "timeout", checkpointStore: InMemoryCheckpointStore(),
            sleeper: { _ in }
        )
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertFalse(outcome.turn.usedAI, "卡住的调用必须降级")
        XCTAssertLessThan(elapsed, 5, "单次调用超时必须快速返回（实测 \(String(format: "%.1f", elapsed))s）")
        XCTAssertEqual(outcome.trace.degradedReason, "planning failed")
    }
}
