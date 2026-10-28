import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// 「清空全部数据」必须真的清空**所有**用户数据表。
///
/// 这条测试对应一个真实漏项：新增 `agent_runs/agent_tool_results`、`import_batches`、
/// `learning_outbox`、`beneficiary_tags` 之后，`wipeAllData` 的清单没跟上——
/// 用户点"清空全部本地数据"后，工具输出里的金额、导入批次里的账户名还留着。
final class WipeCoverageTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
    }

    private func count(_ table: String) async throws -> Int {
        let rows = try await store.rowsForTesting("SELECT COUNT(*) AS v FROM \(table)", [])
        return rows.first?["v"]?.int.map(Int.init) ?? 0
    }

    func testWipeClearsAgentTracesImportBatchesLearningAndBeneficiaryTags() async throws {
        // 1) Agent 留痕（工具输出里是金额）
        let runID = UUID()
        try await store.recordAgentRun(AgentRunRecord(
            id: runID, questionHash: "h", startedAt: Date(), elapsedSeconds: 0.1,
            planningRetries: 0, resumedFromCheckpoint: false, degradedReason: nil,
            usedAI: true, toolNames: ["get_cashflow"], ledgerVersion: 1
        ))
        try await store.recordAgentToolResult(AgentToolResultRecord(
            runID: runID, tool: "get_cashflow",
            argumentsJSON: "{}", resultJSON: "{\"month_expense_minor\":123456}",
            createdAt: Date()
        ))
        // 2) 导入批次（含来源与计数）
        _ = try await store.beginImportBatch(sourceKind: "csv", startedAt: Date())
        // 3) 学习观察
        try await store.recordLearningEvent(LearningEvent(
            occurredAt: Date(), subject: .utterance, changes: [],
            provenance: .ledger, modality: .text
        ))
        // 4) 收款人标签（是人名）
        _ = try await store.ensureBeneficiaryTag(named: "妈妈")

        let runsBefore = try await count("agent_runs")
        XCTAssertEqual(runsBefore, 1)
        let toolBefore = try await count("agent_tool_results")
        XCTAssertEqual(toolBefore, 1)
        let batchesBefore = try await count("import_batches")
        XCTAssertEqual(batchesBefore, 1)
        let learningBefore = try await count("learning_events")
        XCTAssertGreaterThan(learningBefore, 0)
        let tagsBefore = try await count("beneficiary_tags")
        XCTAssertEqual(tagsBefore, 1)

        _ = try await store.wipeAllData()

        let runsAfter = try await count("agent_runs")
        XCTAssertEqual(runsAfter, 0, "Agent 运行留痕必须清掉")
        let toolAfter = try await count("agent_tool_results")
        XCTAssertEqual(toolAfter, 0, "工具输出里的金额必须清掉")
        let batchesAfter = try await count("import_batches")
        XCTAssertEqual(batchesAfter, 0, "导入批次必须清掉")
        let learningAfter = try await count("learning_events")
        XCTAssertEqual(learningAfter, 0, "学习观察必须清掉")
        let tagsAfter = try await count("beneficiary_tags")
        XCTAssertEqual(tagsAfter, 0, "收款人标签必须清掉")
        // 账本元数据保留（版本/世代），但版本已归零
        let metaAfter = try await count("ledger_metadata")
        XCTAssertEqual(metaAfter, 1)
    }
}
