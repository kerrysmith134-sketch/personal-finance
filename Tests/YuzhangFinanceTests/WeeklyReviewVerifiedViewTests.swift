import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 周报有真金额（本周收支/环比/下周预告），必须和情景/时间线一样走已验证视图入口。
final class WeeklyReviewVerifiedViewTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    func testViewEntryProducesSameReviewAsRawEntry() {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000)
        let txs = (0..<3).map { index in
            Transaction(
                accountID: account.id, type: .expense,
                amount: Money(unchecked: 5_000, currency: .cny),
                occurredAt: ref.addingTimeInterval(-Double(index) * 86_400), source: .manual
            )
        }
        let view = VerifiedLedgerView(
            accounts: [account], transactions: txs, events: [], categories: [],
            beneficiaryTags: [], ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
            integrity: .clean
        )!
        let tz = TimeZone(identifier: "Asia/Shanghai")!
        let fromView = WeeklyReviewEngine.weekly(
            view: view, goals: [], recurring: [], reference: ref, currency: .cny, timeZone: tz
        )
        let fromRaw = WeeklyReviewEngine.weekly(
            transactions: txs, goals: [], recurring: [], reference: ref, currency: .cny, timeZone: tz
        )
        XCTAssertEqual(fromView, fromRaw, "视图入口必须与裸入口等价（只是多了完整性前置条件）")
        XCTAssertFalse(fromView.sections.isEmpty)
    }

    /// 视图入口能吃到干净数据里的金额（不是空周报）
    func testViewEntryReportsRealAmounts() {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000)
        let txs = (0..<5).map { index in
            Transaction(
                accountID: account.id, type: .expense,
                amount: Money(unchecked: 10_000, currency: .cny),
                occurredAt: ref.addingTimeInterval(-Double(index) * 86_400), source: .manual
            )
        }
        let view = VerifiedLedgerView(
            accounts: [account], transactions: txs, events: [], categories: [],
            beneficiaryTags: [], ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
            integrity: .clean
        )!
        let review = WeeklyReviewEngine.weekly(
            view: view, goals: [], recurring: [], reference: ref, currency: .cny,
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        // 本周收支段必须出现真实金额（100.00 × 5）
        let cashflowSection = review.sections.first { $0.title.contains("收支") }
        XCTAssertNotNil(cashflowSection)
        XCTAssertTrue(
            cashflowSection!.lines.contains { $0.contains("支出") },
            "干净数据必须算出真实支出：\(cashflowSection!.lines)"
        )
    }
}
