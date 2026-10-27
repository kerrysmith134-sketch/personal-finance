import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
import YuzhangTrust
@testable import YuzhangFinance

/// C-12：证据链必须**控制最终发布文本**。
///
/// 修前 `ClaimVerification.finalStatement` 全仓没有消费方：证据链算完就丢，
/// 未被支持的主张照样原样展示。
final class AnswerQualificationTests: XCTestCase {
    private func claim(_ statement: String) -> Claim {
        Claim(statement: statement, kind: .numeric, evidence: [])
    }

    private func grounded(_ claims: [ClaimVerification], coverage: Double,
                          headline: String = "本月支出 ¥100") -> GroundedAnswer {
        GroundedAnswer(
            answer: FinancialAnswer(
                intent: .unknown, headline: headline, keyMetrics: [],
                evidence: [], calculations: [], caveats: []
            ),
            chain: EvidenceChain(conclusion: headline, nodes: []),
            claims: claims,
            coverage: coverage
        )
    }

    func testUnsupportedClaimQualifiesAndUsesDowngradedStatement() {
        let answer = grounded([
            ClaimVerification(claim: claim("本月支出 ¥100"), supported: true, downgraded: false,
                              finalStatement: "本月支出 ¥100"),
            ClaimVerification(claim: claim("下月会少花 30%"), supported: false, downgraded: true,
                              finalStatement: "下月会少花 30%（可确认的是：这是基于近期节奏的估算）"),
        ], coverage: 0.5)

        XCTAssertTrue(answer.requiresQualification)
        XCTAssertEqual(answer.unsupportedClaims.count, 1)
        XCTAssertTrue(answer.publishedStatement.contains("可确认的是"),
                      "发布文本必须用降级后的措辞：\(answer.publishedStatement)")
        XCTAssertNotNil(answer.qualification)
        XCTAssertTrue(answer.qualification?.contains("1 项") == true)
    }

    func testFullySupportedAnswerNeedsNoQualification() {
        let answer = grounded([
            ClaimVerification(claim: claim("本月支出 ¥100"), supported: true, downgraded: false,
                              finalStatement: "本月支出 ¥100"),
        ], coverage: 1.0)
        XCTAssertFalse(answer.requiresQualification)
        XCTAssertNil(answer.qualification)
        XCTAssertEqual(answer.publishedStatement, "本月支出 ¥100")
    }

    /// 没有主张时退回 headline（不能变成空串）。
    func testEmptyClaimsFallBackToHeadline() {
        let answer = grounded([], coverage: 0)
        XCTAssertEqual(answer.publishedStatement, "本月支出 ¥100")
        XCTAssertNotNil(answer.qualification, "覆盖率为 0 必须说明")
    }
}

/// B-14：装配器与首页的"本月"区间必须一致（右端点包含此刻）。
final class MonthIntervalConsistencyTests: XCTestCase {
    func testTransactionRecordedAtReferenceIsCountedInMonthFlow() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        let atNow = Transaction(
            accountID: account.id, type: .expense,
            amount: Money(unchecked: 5_000, currency: .cny),
            occurredAt: now, source: .manual
        )
        let snapshot = try? FinancialSnapshotBuilder.build(
            accounts: [account], events: [], ledgerVersion: 1, now: now
        )
        let input = SafeToSpendInputBuilder.build(
            transactions: [atNow], accounts: [account], categories: [],
            recurring: [], incomeModel: nil, goals: [],
            bufferMinor: nil, reference: now, currency: .cny, snapshot: snapshot
        )
        // 这笔账正好发生在 reference 时刻：区间含右端点才应算进"本月"
        XCTAssertNotNil(input.riskAdjustmentMinor,
                        "装配器的本月区间必须包含此刻（与首页同一实现）")
    }
}

/// A-07 / B-21：退款金额必须单独可见（不被 `max(0, …)` 抹掉）。
final class RefundAccountingTests: XCTestCase {
    private let currency = CurrencyCode.cny
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func transaction(_ type: TransactionType, _ minor: Int64) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: now, source: .manual
        )
    }

    func testRefundExceedingExpenseIsVisibleNotClampedAway() {
        let summary = CashflowEngine.cashflow(
            transactions: [transaction(.expense, 10_000), transaction(.refund, 30_000)],
            period: DateInterval(start: now.addingTimeInterval(-86_400), duration: 2 * 86_400),
            currency: .cny
        )
        XCTAssertEqual(summary.expenseMinor, 0, "支出净额不为负（展示口径）")
        XCTAssertEqual(summary.refundMinor, 30_000, "退款原始金额必须可还原")
        XCTAssertTrue(summary.refundExceedsRawExpense, "退得比花得多时必须能被识别")
    }

    func testNormalRefundReducesExpenseAndIsReported() {
        let summary = CashflowEngine.cashflow(
            transactions: [transaction(.expense, 10_000), transaction(.refund, 4_000)],
            period: DateInterval(start: now.addingTimeInterval(-86_400), duration: 2 * 86_400),
            currency: .cny
        )
        XCTAssertEqual(summary.expenseMinor, 6_000)
        XCTAssertEqual(summary.refundMinor, 4_000)
        XCTAssertFalse(summary.refundExceedsRawExpense)
    }
}
