import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// C1（PRD v3 S4）：议价话术包 / 换汇成本归因 / 取消指引——确定性、不吹、可测试。
final class BillNegotiationAndFXTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    // MARK: - 议价话术包

    func testNegotiationPlanIsDeterministicAndHonest() {
        let first = BillNegotiationPlanner.plan(
            merchantName: "测试宽带", amountMinor: 12_900, currency: .cny
        )
        let second = BillNegotiationPlanner.plan(
            merchantName: "测试宽带", amountMinor: 12_900, currency: .cny
        )
        XCTAssertEqual(first, second, "同输入必须稳定（可重放）")
        XCTAssertTrue(first.scriptLines.contains { $0.contains("测试宽带") })
        XCTAssertTrue(first.scriptLines.contains { $0.contains("12,900") || $0.contains("129.00") } ||
                      first.scriptLines.contains { $0.contains("129") },
                      "话术里要带上金额，用户才能直接照读：\(first.scriptLines)")
        XCTAssertFalse(first.preparations.isEmpty)
        XCTAssertFalse(first.objections.isEmpty)
        XCTAssertFalse(first.disclaimer.isEmpty)
        // 不能有"保证降价"这种承诺
        let corpus = first.scriptLines.joined() + first.disclaimer
        XCTAssertFalse(corpus.contains("保证能省"))
        XCTAssertFalse(corpus.contains("一定降"))
    }

    func testNonCNYPlanDoesNotFabricateNumberText() {
        let plan = BillNegotiationPlanner.plan(
            merchantName: "Netflix", amountMinor: 1_599,
            currency: CurrencyCode(unchecked: "USD")
        )
        XCTAssertTrue(plan.scriptLines.contains { $0.contains("该币种金额") },
                      "非本币不拼金额文案（币种呈现唯一口径）")
    }

    // MARK: - 换汇成本归因

    private func fxTransaction(
        amountMinor: Int64 = 10_000, currency: CurrencyCode = CurrencyCode(unchecked: "USD"),
        effectMinor: Int64 = 72_000, corrected: Int64? = nil
    ) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: amountMinor, currency: currency),
            occurredAt: now, source: .manual,
            effectAmountMinor: effectMinor, effectCurrency: .cny,
            correctedEffectAmountMinor: corrected
        )
    }

    func testFXCostRequiresCorrectedBankAmount() {
        let uncorrected = FXCostAttributionEngine.assess(
            transactions: [fxTransaction()], referenceCurrency: .cny
        )
        XCTAssertEqual(uncorrected.unattributableCount, 1, "没校正银行入账 → 无法归因")
        XCTAssertEqual(uncorrected.totalCostMinor, 0)
        XCTAssertTrue(uncorrected.headline.contains("暂无法归因"), uncorrected.headline)
    }

    func testFXCostIsBankActualMinusReference() {
        let report = FXCostAttributionEngine.assess(
            transactions: [fxTransaction(effectMinor: 72_000, corrected: 72_360)],
            referenceCurrency: .cny
        )
        XCTAssertEqual(report.lines.count, 1)
        XCTAssertEqual(report.lines[0].costMinor, 360)
        XCTAssertEqual(report.totalCostMinor, 360)
        XCTAssertTrue(report.headline.contains("换汇成本"))
        XCTAssertTrue(report.disclaimer.contains("未校正"), "免责声明要说清可归因范围")
    }

    func testFXCostZeroWhenBankRateNotWorse() {
        let report = FXCostAttributionEngine.assess(
            transactions: [fxTransaction(effectMinor: 72_000, corrected: 71_800)],
            referenceCurrency: .cny
        )
        XCTAssertEqual(report.totalCostMinor, 0, "银行更划算时不算成本")
        XCTAssertTrue(report.headline.contains("没有可见成本") || report.headline.contains("换汇支出"),
                      report.headline)
    }

    func testReferenceCurrencyTransactionsAreIgnored() {
        let domestic = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 3_000, currency: .cny),
            occurredAt: now, source: .manual
        )
        let report = FXCostAttributionEngine.assess(
            transactions: [domestic], referenceCurrency: .cny
        )
        XCTAssertTrue(report.lines.isEmpty)
        XCTAssertEqual(report.unattributableCount, 0)
    }

    // MARK: - 取消指引

    func testCancelGuidanceSaysHowWithoutPretendingToDoIt() {
        let steps = SubscriptionCancelGuidance.steps
        XCTAssertFalse(steps.isEmpty)
        XCTAssertTrue(steps.contains { $0.contains("设置") })
        XCTAssertTrue(steps.contains { $0.contains("账本") })
        let summary = SubscriptionCancelGuidance.summary(merchantName: "测试订阅")
        XCTAssertTrue(summary.contains("测试订阅"))
    }
}
