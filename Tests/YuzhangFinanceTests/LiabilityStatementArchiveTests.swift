import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C12-B v3：账单留档（账单周期切分 + 摘要派生）。
final class LiabilityStatementArchiveTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func date(_ y: Int, _ m: Int, _ d: Int) -> Date {
        calendar.date(from: DateComponents(year: y, month: m, day: d))!
    }

    func testClosedCyclesAreLatestFirst() {
        let cycles = LiabilityStatementArchiver.closedCycles(
            statementDay: 5, now: date(2026, 11, 20), calendar: calendar, count: 2
        )
        XCTAssertEqual(cycles.count, 2)
        XCTAssertEqual(cycles[0].start, date(2026, 10, 5))
        XCTAssertEqual(cycles[0].end, date(2026, 11, 5))
        XCTAssertEqual(cycles[1].start, date(2026, 9, 5))
        XCTAssertEqual(cycles[1].end, date(2026, 10, 5))
        // 当前周期（11-05 起）不应出现在"已结束"里
        XCTAssertFalse(cycles.contains { $0.contains(date(2026, 11, 20)) })
    }

    func testBuildStatementsUsesCycleTransactions() {
        let card = AccountID()
        var terms = LiabilityTerms(
            accountID: card, kind: .creditCard, creditLimitMinor: 1_000_000,
            aprBps: 1800, statementDay: 5, dueDay: 25,
            minimumPaymentBps: 1000, minimumPaymentMinor: nil, createdAt: date(2026, 1, 1)
        )
        _ = terms
        let transactions = [
            Transaction(
                accountID: card, type: .expense,
                amount: Money(unchecked: 30_000, currency: .cny),
                occurredAt: date(2026, 10, 10), source: .manual
            ),
            Transaction(
                accountID: card, type: .expense,
                amount: Money(unchecked: 20_000, currency: .cny),
                occurredAt: date(2026, 9, 10), source: .manual
            ),
            // 期外（当前周期）不应计入任一期
            Transaction(
                accountID: card, type: .expense,
                amount: Money(unchecked: 5_000, currency: .cny),
                occurredAt: date(2026, 11, 10), source: .manual
            ),
        ]
        let statements = LiabilityStatementArchiver.buildStatements(
            terms: terms, transactions: transactions, now: date(2026, 11, 20),
            calendar: calendar, count: 2
        )
        XCTAssertEqual(statements.count, 2)
        XCTAssertEqual(statements[0].spendMinor, 30_000)
        XCTAssertEqual(statements[1].spendMinor, 20_000)
        XCTAssertEqual(statements[0].netIncreaseMinor, 30_000)
    }

    func testStatementRepaymentAssessmentHeuristics() {
        let account = AccountID()
        let start = date(2026, 10, 5)
        let end = date(2026, 11, 5)
        func make(spend: Int64, payments: Int64) -> LiabilityStatement {
            LiabilityStatement(
                accountID: account, periodStart: start, periodEnd: end,
                spendMinor: spend, refundsMinor: 0, paymentsMinor: payments,
                netIncreaseMinor: spend, createdAt: end
            )
        }
        XCTAssertEqual(StatementRepaymentAssessment.assess(make(spend: 10_000, payments: 0)), .noPayment)
        XCTAssertEqual(StatementRepaymentAssessment.assess(make(spend: 10_000, payments: 4_000)), .partial)
        XCTAssertEqual(StatementRepaymentAssessment.assess(make(spend: 10_000, payments: 10_000)), .likelyPaid)
        XCTAssertEqual(StatementRepaymentAssessment.assess(make(spend: 0, payments: 0)), .likelyPaid,
                       "没有消费的月份视为已结清")
    }

    func testNoStatementDayMeansNoArchive() {
        let terms = LiabilityTerms(
            accountID: AccountID(), kind: .consumerLoan, createdAt: date(2026, 1, 1)
        )
        XCTAssertTrue(LiabilityStatementArchiver.buildStatements(
            terms: terms, transactions: [], now: date(2026, 11, 20), calendar: calendar
        ).isEmpty)
    }
}
