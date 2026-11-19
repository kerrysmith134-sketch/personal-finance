import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// B7（docs/40）：新引擎（S2–S6）的长跑基准，仅在 YZ_LONG_BENCHMARK=1 时运行
/// （与仓库既有 `LongBenchmark` 同一开关，CI 每周定时任务会跑）。
final class LongBenchmarkNewEngines: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    func testNewEnginesOn20kTransactions() throws {
        guard ProcessInfo.processInfo.environment["YZ_LONG_BENCHMARK"] == "1" else {
            throw XCTSkip("YZ_LONG_BENCHMARK != 1，跳过新引擎长跑基准")
        }
        let count = 20_000
        var transactions: [Transaction] = []
        transactions.reserveCapacity(count)
        for index in 0..<count {
            transactions.append(Transaction(
                accountID: AccountID(), type: .expense,
                amount: Money(unchecked: Int64(100 + index % 900), currency: .cny),
                // 5 分钟一笔：相邻两笔（同原话）必落在 24h 窗口内，制造重复候选
                occurredAt: now.addingTimeInterval(-Double(index) * 300),
                categoryID: index % 3 == 0 ? CategoryID() : nil,
                rawInput: "咖啡 \(index / 2)",
                source: .text
            ))
        }

        let qualityStart = Date()
        let duplicates = FinancialDataQualityEngine.duplicateSuspectCount(in: transactions)
        let qualityElapsed = Date().timeIntervalSince(qualityStart)
        XCTAssertGreaterThan(duplicates, 0)
        XCTAssertLessThan(qualityElapsed, 15, "2 万笔重复扫描耗 \(Int(qualityElapsed))s")

        let outcomeStart = Date()
        var envelopes: [ActionEnvelope] = []
        envelopes.reserveCapacity(2_000)
        for index in 0..<2_000 {
            var envelope = try ActionEnvelope.propose(
                capability: .budgetAdjust, intent: "基准",
                evidence: [EvidenceRef(kind: .fact, id: "f", label: "证据")],
                impact: ActionImpact(affectedCount: 1, amountMinorDelta: 0, summary: ""),
                previewText: "基准 \\(index)", autonomyLevel: "confirm",
                payloadJSON: "{}", idempotencyKey: "bench-\\(index)", at: now
            )
            envelope = try ActionEnvelopeMachine.transition(envelope, to: .authorized, at: now)
            envelope = try ActionEnvelopeMachine.transition(envelope, to: .executing, at: now)
            envelope = try ActionEnvelopeMachine.transition(envelope, to: .verified, at: now)
            envelopes.append(envelope)
        }
        let stats = ActionOutcomeStats.compute(from: envelopes)
        _ = AgentReliabilityReport.compose(stats: stats, envelopes: envelopes)
        let outcomeElapsed = Date().timeIntervalSince(outcomeStart)
        XCTAssertLessThan(outcomeElapsed, 10, "2 千信封聚合耗 \(Int(outcomeElapsed))s")

        print("[LongBenchmarkNewEngines] duplicate=\(duplicates) quality=\(Int(qualityElapsed))s outcome=\(Int(outcomeElapsed))s")
    }
}
