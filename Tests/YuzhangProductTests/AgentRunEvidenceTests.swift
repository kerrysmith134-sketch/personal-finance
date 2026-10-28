import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangProduct

/// 证据回读：从留痕生成"上次回答的证据"展示数据。
final class AgentRunEvidenceTests: XCTestCase {
    private let runID = UUID()

    private func makeRun(
        usedAI: Bool = true, degraded: String? = nil, resumed: Bool = false,
        ledgerVersion: Int64? = nil
    ) -> AgentRunRecord {
        AgentRunRecord(
            id: runID, questionHash: "h",
            startedAt: Date(timeIntervalSince1970: 1_760_000_000),
            elapsedSeconds: 1.2, planningRetries: 0,
            resumedFromCheckpoint: resumed, degradedReason: degraded,
            usedAI: usedAI, toolNames: ["safe_to_spend", "get_budgets"],
            ledgerVersion: ledgerVersion
        )
    }

    private func makeTool(_ name: String, _ output: String) -> AgentToolResultRecord {
        AgentToolResultRecord(
            runID: runID, tool: name, argumentsJSON: "{}",
            resultJSON: output, createdAt: Date(timeIntervalSince1970: 1_760_000_001)
        )
    }

    func testHeadlineSummarizesRun() {
        let evidence = AgentRunEvidence.make(
            run: makeRun(), tools: [], models: ["deepseek-chat"],
            calendar: Calendar(identifier: .gregorian)
        )
        XCTAssertTrue(evidence.headline.contains("2 个工具"), evidence.headline)
        XCTAssertTrue(evidence.headline.contains("deepseek-chat"), evidence.headline)
        XCTAssertNil(evidence.degradedNote)
    }

    /// 证据必须标出"当时是哪一版账本"，否则事后看到的是两版数据混在一起的结论。
    func testHeadlineIncludesLedgerVersion() {
        let evidence = AgentRunEvidence.make(run: makeRun(ledgerVersion: 41), tools: [], models: [])
        XCTAssertTrue(evidence.headline.contains("账本 v41"), evidence.headline)
    }

    func testRowsCarryPreviewsAndArguments() {
        let evidence = AgentRunEvidence.make(
            run: makeRun(),
            tools: [makeTool("safe_to_spend", "{\"safe_minor\":100000}")],
            models: []
        )
        XCTAssertEqual(evidence.rows.count, 1)
        XCTAssertEqual(evidence.rows[0].tool, "safe_to_spend")
        XCTAssertTrue(evidence.rows[0].preview.contains("safe_minor"))
        XCTAssertFalse(evidence.rows[0].hasArguments, "空参数不该显示参数行")
    }

    func testDegradedNoteExplainsFallback() {
        let noAI = AgentRunEvidence.make(
            run: makeRun(usedAI: false, degraded: "规划失败：超时"), tools: [], models: []
        )
        XCTAssertEqual(noAI.degradedNote, "这次没走成 AI 编排：规划失败：超时")

        let degraded = AgentRunEvidence.make(
            run: makeRun(degraded: "firewall"), tools: [], models: []
        )
        XCTAssertEqual(degraded.degradedNote, "降级原因：firewall")

        let resumed = AgentRunEvidence.make(run: makeRun(resumed: true), tools: [], models: [])
        XCTAssertTrue(resumed.headline.contains("从断点续跑"))
    }
}
