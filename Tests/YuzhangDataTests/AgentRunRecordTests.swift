import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// P1-4：Agent 运行与工具结果必须持久化——出问题时能复现"AI 查了什么、拿到什么"。
final class AgentRunRecordTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
    }

    func testRunAndToolResultsRoundTrip() async throws {
        let runID = UUID()
        try await store.recordAgentRun(AgentRunRecord(
            id: runID,
            questionHash: "abc123",
            startedAt: Date(timeIntervalSince1970: 1_760_000_000),
            elapsedSeconds: 1.25,
            planningRetries: 1,
            resumedFromCheckpoint: true,
            degradedReason: nil,
            usedAI: true,
            toolNames: ["safe_to_spend", "get_budgets"]
        ))
        try await store.recordAgentToolResult(AgentToolResultRecord(
            runID: runID, tool: "safe_to_spend",
            argumentsJSON: "{}", resultJSON: "{\"safe_minor\":100000}",
            createdAt: Date(timeIntervalSince1970: 1_760_000_001)
        ))
        try await store.recordAgentToolResult(AgentToolResultRecord(
            runID: runID, tool: "get_budgets",
            argumentsJSON: "{\"month\":\"2026-10\"}", resultJSON: "[]",
            createdAt: Date(timeIntervalSince1970: 1_760_000_002)
        ))

        let runs = try await store.fetchAgentRuns(limit: 5)
        let saved = try XCTUnwrap(runs.first)
        XCTAssertEqual(saved.id, runID)
        XCTAssertEqual(saved.questionHash, "abc123")
        XCTAssertEqual(saved.planningRetries, 1)
        XCTAssertTrue(saved.resumedFromCheckpoint)
        XCTAssertTrue(saved.usedAI)
        XCTAssertEqual(saved.toolNames, ["safe_to_spend", "get_budgets"])

        let results = try await store.fetchAgentToolResults(runID: runID)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results.map(\.tool), ["safe_to_spend", "get_budgets"])
        XCTAssertTrue(results[0].resultJSON.contains("safe_minor"))
    }

    /// 只记运行、没有工具结果（例如纯问答）也要能读。
    func testRunWithoutToolsIsReadable() async throws {
        try await store.recordAgentRun(AgentRunRecord(
            questionHash: "deadbeef",
            startedAt: Date(),
            elapsedSeconds: 0.3,
            planningRetries: 0,
            resumedFromCheckpoint: false,
            degradedReason: "云端 AI 这次没有给出回答",
            usedAI: false,
            toolNames: []
        ))
        let runs = try await store.fetchAgentRuns(limit: 1)
        XCTAssertEqual(runs.first?.questionHash, "deadbeef")
        XCTAssertEqual(runs.first?.degradedReason, "云端 AI 这次没有给出回答")
        let id = try XCTUnwrap(runs.first?.id)
        let results = try await store.fetchAgentToolResults(runID: id)
        XCTAssertTrue(results.isEmpty)
    }
}

/// ai_runs ↔ agent_runs 关联：按运行 ID 查该次运行的全部模型调用。
final class AIRunAgentLinkTests: XCTestCase {
    func testFetchAIRunsByAgentRunID() async throws {
        let store = try LedgerStore(inMemory: true)
        let runID = UUID()
        try await store.recordAgentRun(AgentRunRecord(
            id: runID, questionHash: "h", startedAt: Date(), elapsedSeconds: 0.1,
            planningRetries: 0, resumedFromCheckpoint: false, degradedReason: nil,
            usedAI: true, toolNames: []
        ))
        func airRun(_ id: String, agentRunID: UUID?) -> AIRun {
            AIRun(
                agent: "AskAgent", model: "m", promptVersion: "p",
                schemaVersion: "s", inputHash: id,
                status: .completed, startedAt: Date(), agentRunID: agentRunID
            )
        }
        try await store.recordAIRun(airRun("in-run", agentRunID: runID))
        try await store.recordAIRun(airRun("other", agentRunID: UUID()))

        let linked = try await store.fetchAIRuns(agentRunID: runID)
        XCTAssertEqual(linked.count, 1)
        XCTAssertEqual(linked.first?.inputHash, "in-run")
        XCTAssertEqual(linked.first?.agentRunID, runID)
    }
}

/// 运行留痕的版本戳与"最近一次运行"的便宜查询。
final class AgentRunVersioningTests: XCTestCase {
    func testLedgerVersionRoundTripAndLatestID() async throws {
        let store = try LedgerStore(inMemory: true)
        let older = UUID(), newer = UUID()
        try await store.recordAgentRun(AgentRunRecord(
            id: older, questionHash: "old",
            startedAt: Date(timeIntervalSince1970: 1_760_000_000), elapsedSeconds: 0,
            planningRetries: 0, resumedFromCheckpoint: false, degradedReason: nil,
            usedAI: true, toolNames: [], ledgerVersion: 41
        ))
        try await store.recordAgentRun(AgentRunRecord(
            id: newer, questionHash: "new",
            startedAt: Date(timeIntervalSince1970: 1_760_000_100), elapsedSeconds: 0,
            planningRetries: 0, resumedFromCheckpoint: false, degradedReason: nil,
            usedAI: true, toolNames: [], ledgerVersion: 42
        ))

        let latest = try await store.latestAgentRunID()
        XCTAssertEqual(latest, newer, "latestAgentRunID 要按时间取最新")

        let runs = try await store.fetchAgentRuns(limit: 2)
        XCTAssertEqual(runs.first?.ledgerVersion, 42, "版本戳必须持久化")
        XCTAssertEqual(runs.last?.ledgerVersion, 41)
    }
}
