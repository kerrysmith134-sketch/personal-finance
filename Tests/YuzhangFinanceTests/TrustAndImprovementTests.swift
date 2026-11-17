import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// S5（YuZhang 2.0）：数据质量 / 代理可靠性 / 财务改善 三个面板的判定口径。
final class TrustAndImprovementTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    // MARK: - 数据质量

    private func quality(
        txns: Int = 100, uncategorized: Int = 0, duplicates: Int = 0,
        missingBalances: Int = 0, badRows: Int = 0, days: Int = 60, receipts: Int = 0
    ) -> DataQualitySignals {
        DataQualitySignals(
            transactionCount: txns, uncategorizedCount: uncategorized,
            duplicateSuspectCount: duplicates, missingBalanceAccountCount: missingBalances,
            badRowCount: badRows, daysObserved: days, unlinkedReceiptCount: receipts
        )
    }

    func testCleanDataIsHealthyAndAllowsAdvice() {
        let report = FinancialDataQualityEngine.assess(quality())
        XCTAssertTrue(report.canGiveDeterministicAdvice)
        XCTAssertTrue(report.issues.isEmpty)
        XCTAssertEqual(report.score, 100)
        XCTAssertEqual(report.headline, "数据质量良好。")
    }

    /// 阻断级：坏行/缺余额 → **不许给确定性建议**（Fail Closed）。
    func testBlockingIssuesDisableDeterministicAdvice() {
        let badRows = FinancialDataQualityEngine.assess(quality(badRows: 3))
        XCTAssertFalse(badRows.canGiveDeterministicAdvice)
        XCTAssertEqual(badRows.issues.first?.severity, .blocking)
        XCTAssertTrue(badRows.headline.contains("不完整"))

        let missing = FinancialDataQualityEngine.assess(quality(missingBalances: 1))
        XCTAssertFalse(missing.canGiveDeterministicAdvice)
    }

    func testUncategorizedRatioAboveTwentyPercentWarns() {
        let report = FinancialDataQualityEngine.assess(quality(txns: 100, uncategorized: 25))
        XCTAssertTrue(report.canGiveDeterministicAdvice, "未分类只是精度问题，不是阻断")
        XCTAssertTrue(report.issues.contains { $0.title.contains("未分类") })
        XCTAssertLessThan(report.score, 100)
    }

    func testSmallUncategorizedRatioIsNotAnIssue() {
        let report = FinancialDataQualityEngine.assess(quality(txns: 100, uncategorized: 5))
        XCTAssertFalse(report.issues.contains { $0.title.contains("未分类") })
    }

    func testShortObservationWindowWarns() {
        let report = FinancialDataQualityEngine.assess(quality(days: 5))
        XCTAssertTrue(report.issues.contains { $0.title.contains("积累") })
    }

    func testDuplicateAndReceiptSignalsAppear() {
        let report = FinancialDataQualityEngine.assess(quality(duplicates: 2, receipts: 4))
        XCTAssertTrue(report.issues.contains { $0.title.contains("重复") })
        XCTAssertTrue(report.issues.contains { $0.severity == .info })
    }

    // MARK: - 代理可靠性

    private func envelope(
        _ capability: ActionCapability, _ state: EnvelopeState, key: String, reason: String? = nil
    ) throws -> ActionEnvelope {
        var e = try ActionEnvelope.propose(
            capability: capability, intent: "动作 \(key)",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "证据")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 0, summary: "影响"),
            previewText: "动作 \(key)", autonomyLevel: "confirm",
            payloadJSON: "{}", idempotencyKey: key, at: now
        )
        if state == .proposed { return e }
        e = try ActionEnvelopeMachine.transition(e, to: .authorized, at: now)
        e = try ActionEnvelopeMachine.transition(e, to: .executing, at: now)
        switch state {
        case .verified: return try ActionEnvelopeMachine.transition(e, to: .verified, at: now)
        case .failed:
            return try ActionEnvelopeMachine.transition(e, to: .failed, at: now, failureReason: reason ?? "读回不一致")
        case .revoked:
            let v = try ActionEnvelopeMachine.transition(e, to: .verified, at: now)
            return try ActionEnvelopeMachine.transition(v, to: .revoked, at: now)
        default: return e
        }
    }

    func testReliabilityReportSummarizesOutcomesAndIncidents() throws {
        let envelopes = [
            try envelope(.budgetAdjust, .verified, key: "r1"),
            try envelope(.budgetAdjust, .failed, key: "r2", reason: "读回不一致"),
            try envelope(.categorizeBatch, .revoked, key: "r3"),
        ]
        let stats = ActionOutcomeStats.compute(from: envelopes)
        let report = AgentReliabilityReport.compose(stats: stats, envelopes: envelopes)
        XCTAssertTrue(report.headline.contains("已执行 3 次"), report.headline)
        XCTAssertEqual(report.incidents.count, 2, "失败与撤销各一条")
        XCTAssertTrue(report.incidents.contains { $0.contains("没办成") })
        XCTAssertTrue(report.incidents.contains { $0.contains("已撤销") })
        XCTAssertEqual(report.capabilities.count, 2)
    }

    func testReliabilityReportEmptyState() {
        let report = AgentReliabilityReport.compose(
            stats: ActionOutcomeStats(byCapability: [:]), envelopes: []
        )
        XCTAssertEqual(report.headline, "还没有执行过代理动作。")
        XCTAssertTrue(report.incidents.isEmpty)
        XCTAssertTrue(report.capabilities.isEmpty)
    }

    // MARK: - 财务改善

    private func improvement(
        current: Double? = 20, previous: Double? = 10,
        buffer: Double? = 4, netWorthDelta: Int64? = 100_000,
        currency: CurrencyCode = .cny
    ) -> FinancialImprovementSignals {
        FinancialImprovementSignals(
            currentSavingsRatePercent: current, previousSavingsRatePercent: previous,
            bufferCoverageMonths: buffer, netWorthDeltaMinor: netWorthDelta, currency: currency
        )
    }

    func testImprovementHighlightsSavingsRateAndBuffer() {
        let report = FinancialImprovementEngine.assess(improvement())
        XCTAssertTrue(report.hasMeasurableImprovement)
        XCTAssertTrue(report.lines.contains { $0.contains("储蓄率") && $0.contains("提升") })
        XCTAssertTrue(report.lines.contains { $0.contains("应急储备") })
        XCTAssertEqual(report.disclaimer, FinancialImprovementReport.defaultDisclaimer,
                       "必须带免责声明：改善不全是产品的功劳")
    }

    func testImprovementDoesNotHideRegression() {
        let report = FinancialImprovementEngine.assess(improvement(current: 5, previous: 15, netWorthDelta: -50_000))
        XCTAssertFalse(report.hasMeasurableImprovement)
        XCTAssertTrue(report.lines.contains { $0.contains("降到") }, report.lines.joined(separator: "；"))
        XCTAssertTrue(report.lines.contains { $0.contains("减少") })
    }

    func testNonCNYNetWorthDoesNotFabricateAmountText() {
        let report = FinancialImprovementEngine.assess(improvement(currency: CurrencyCode(unchecked: "USD")))
        XCTAssertTrue(report.lines.contains { $0.contains("非本币") })
    }

    /// 审计补充（S6 复查）：净资产差为 Int64.min 时 `abs` 会 trap——必须走安全幅值。
    func testExtremeNetWorthDeltaDoesNotTrap() {
        let report = FinancialImprovementEngine.assess(
            improvement(netWorthDelta: Int64.min)
        )
        XCTAssertTrue(report.lines.contains { $0.contains("减少") }, report.lines.joined(separator: "；"))
    }

    func testImprovementWithoutDataIsHonest() {
        let report = FinancialImprovementEngine.assess(FinancialImprovementSignals(
            currentSavingsRatePercent: nil, previousSavingsRatePercent: nil,
            bufferCoverageMonths: nil, netWorthDeltaMinor: nil, currency: .cny
        ))
        XCTAssertFalse(report.hasMeasurableImprovement)
        XCTAssertTrue(report.lines.first?.contains("看不出") ?? false, report.lines.joined(separator: "；"))
    }
}

/// 数据质量面板的"疑似重复"全量扫描（与 DuplicateDetector 同口径）。
extension TrustAndImprovementTests {
    private func tx(_ rawInput: String?, at offsetHours: Double, status: FinancialStatus = .active) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 3_000, currency: .cny),
            occurredAt: now.addingTimeInterval(offsetHours * 3_600),
            rawInput: rawInput, source: .text, financialStatus: status
        )
    }

    func testDuplicateScanCountsSameRawInputWithinWindow() {
        XCTAssertEqual(FinancialDataQualityEngine.duplicateSuspectCount(in: [
            tx("咖啡 35", at: 0), tx(" 咖啡 35 ", at: 2),
        ]), 1, "同原话、2 小时内 → 1 处疑似重复")

        XCTAssertEqual(FinancialDataQualityEngine.duplicateSuspectCount(in: [
            tx("咖啡 35", at: 0), tx("咖啡 35", at: 30),
        ]), 0, "超过 24 小时不算重复")

        XCTAssertEqual(FinancialDataQualityEngine.duplicateSuspectCount(in: [
            tx("咖啡 35", at: 0), tx("午饭 35", at: 1),
        ]), 0, "不同原话不算重复")

        XCTAssertEqual(FinancialDataQualityEngine.duplicateSuspectCount(in: [
            tx("咖啡 35", at: 0), tx("咖啡 35", at: 2, status: .reversed),
        ]), 0, "已冲销的不参与重复检测")
    }
}
