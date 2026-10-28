import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData
@testable import YuzhangFinance

/// 恢复备份 = 回到备份那一刻：**指向旧账本的留痕必须作废**，
/// 否则证据面板会展示"已经不存在的钱"。
final class RestoreClearsStaleTracesTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_760_000_000)

    private func count(_ store: LedgerStore, _ table: String) async throws -> Int {
        let rows = try await store.rowsForTesting("SELECT COUNT(*) AS v FROM \(table)", [])
        return rows.first?["v"]?.int.map(Int.init) ?? 0
    }

    func testRestoreClearsAgentTracesAndImportBatchesButKeepsAIRuns() async throws {
        // 源库：一笔支出 + 一些留痕，导出备份
        let source = try LedgerStore(inMemory: true)
        try await source.seedDefaultCategories()
        let account = try await source.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true
        )
        let tx = try await source.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("restore-trace-1"), type: .expense,
            amount: Money(unchecked: 12_300, currency: .cny), accountID: account.id,
            occurredAt: base, source: .manual
        ))
        _ = tx
        let sourceAccounts = try await source.fetchAccounts()
        let sourceTransactions = try await source.fetchTransactions()
        let sourceEvents = (try? await source.fetchEvents()) ?? []
        let sourceCategories = try await source.fetchCategories()
        let backup = try LedgerExporter.jsonBackup(
            accounts: sourceAccounts, transactions: sourceTransactions, events: sourceEvents,
            exportedAt: base,
            categoryNames: Dictionary(uniqueKeysWithValues: sourceCategories.map { ($0.id, $0.name) }),
            personalization: try? await source.personalizationPayload()
        )

        // 目标库：先有"恢复后会产生"的旧留痕（指向旧账本）
        let target = try LedgerStore(inMemory: true)
        try await target.seedDefaultCategories()
        let runID = UUID()
        try await target.recordAgentRun(AgentRunRecord(
            id: runID, questionHash: "h", startedAt: base, elapsedSeconds: 0.2,
            planningRetries: 0, resumedFromCheckpoint: false, degradedReason: nil,
            usedAI: true, toolNames: ["get_cashflow"], ledgerVersion: 3
        ))
        try await target.recordAgentToolResult(AgentToolResultRecord(
            runID: runID, tool: "get_cashflow",
            argumentsJSON: "{}", resultJSON: "{\"month_expense_minor\":99999}",
            createdAt: base
        ))
        _ = try await target.beginImportBatch(sourceKind: "csv", startedAt: base)
        try await target.recordAIRun(AIRun(
            agent: "AskAgent", model: "m", promptVersion: "p", schemaVersion: "s",
            inputHash: "audit-1", status: .completed, startedAt: base
        ))
        let runsBefore = try await count(target, "agent_runs")
        XCTAssertEqual(runsBefore, 1)
        let aiBefore = try await count(target, "ai_runs")
        XCTAssertEqual(aiBefore, 1)

        // 恢复
        let decoded = try LedgerExporter.decodeBackup(backup)
        _ = decoded
        let report = try await target.restoreBackup(
            accounts: decoded.accounts, transactions: decoded.transactions, events: decoded.events,
            categoryNames: decoded.categoryNames ?? [:], merchantNames: decoded.merchantNames ?? [:],
            personalization: decoded.personalization
        )

        let runsAfter = try await count(target, "agent_runs")
        let toolsAfter = try await count(target, "agent_tool_results")
        let batchesAfter = try await count(target, "import_batches")
        XCTAssertEqual(report.staleTracesCleared, 3, "报告要如实写出作废了几条（运行+工具结果+导入批次）")
        XCTAssertEqual(runsAfter, 0, "恢复后不得保留指向旧账本的运行留痕")
        XCTAssertEqual(toolsAfter, 0, "工具输出（含金额）必须作废")
        XCTAssertEqual(batchesAfter, 0, "恢复后导入批次上下文失效")
        let aiAfter = try await count(target, "ai_runs")
        XCTAssertEqual(aiAfter, 1, "ai_runs 只有哈希与模型标识，属审计链，恢复不该删")
    }
}
