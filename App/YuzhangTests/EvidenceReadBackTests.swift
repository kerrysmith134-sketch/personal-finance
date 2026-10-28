import XCTest
import Foundation
@testable import YuzhangData
import YuzhangDomain
@testable import YuzhangProduct
@testable import yuzhang

/// Ask 的"上次回答证据"回读（P1-4/阶段 P）：走真实的 AppModel + 真实账本，
/// 验证"写入留痕 → 回读 → 缓存 → 账本被清空后缓存失效"这条完整链路。
final class EvidenceReadBackTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-evidence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        AppDataDirectory.setOverride(tempDir)
    }

    override func tearDownWithError() throws {
        AppDataDirectory.setOverride(nil)
        if let tempDir { try? FileManager.default.removeItem(at: tempDir) }
    }

    @MainActor
    func testEvidenceReadBackAndCacheInvalidation() async throws {
        let model = AppModel()
        await model.bootstrap()
        let store = try XCTUnwrap(model.ledgerStoreForTesting())
        await model.refresh()
        let version = model.ledgerVersion

        // 造一条运行留痕（含工具输出与模型调用）
        let runID = UUID()
        try await store.recordAgentRun(AgentRunRecord(
            id: runID, questionHash: "h", startedAt: Date(), elapsedSeconds: 0.3,
            planningRetries: 0, resumedFromCheckpoint: false, degradedReason: nil,
            usedAI: true, toolNames: ["get_cashflow"], ledgerVersion: version
        ))
        try await store.recordAgentToolResult(AgentToolResultRecord(
            runID: runID, tool: "get_cashflow",
            argumentsJSON: "{}", resultJSON: "{\"month_expense_minor\":12345}",
            createdAt: Date()
        ))
        try await store.recordAIRun(AIRun(
            agent: "AskAgent", model: "deepseek-chat", promptVersion: "p", schemaVersion: "s",
            inputHash: "h1", status: .completed, startedAt: Date(), agentRunID: runID
        ))

        await model.loadLastRunEvidence()
        let evidence = try XCTUnwrap(model.lastRunEvidence, "应能从留痕回读证据")
        XCTAssertTrue(evidence.headline.contains("deepseek-chat"), evidence.headline)
        XCTAssertTrue(evidence.headline.contains("账本 v\(version)"), evidence.headline)
        XCTAssertEqual(evidence.rows.first?.tool, "get_cashflow")
        XCTAssertTrue(evidence.rows.first?.preview.contains("12345") == true)

        // 缓存命中：同一运行再读一次，结果不变（不重复查明细，但结果必须一致）
        let firstHeadline = evidence.headline
        await model.loadLastRunEvidence()
        XCTAssertEqual(model.lastRunEvidence?.headline, firstHeadline)

        // 账本被清空（留痕随之作废）→ 缓存必须失效，不能继续展示旧证据
        _ = try await store.wipeAllData()
        await model.loadLastRunEvidence()
        XCTAssertNil(model.lastRunEvidence, "留痕已清空，证据必须消失而不是继续显示旧数据")
    }
}
