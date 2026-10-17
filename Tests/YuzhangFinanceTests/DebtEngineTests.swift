import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 债务/贷款引擎：月供与总利息、提前还款节省、还款优先序、自然语言抽参。
/// 对标 YNAB 的 Loan calculator，但按语账原则：确定性计算 + 可解释 + 只读推演。
final class DebtEngineTests: XCTestCase {
    /// 已知基准：房贷 100 万 / 30 年 / 4.1% → 月供约 ¥4,832，总利息约 ¥73.9 万。
    func testAmortizeMatchesKnownMortgage() throws {
        let plan = try XCTUnwrap(DebtEngine.amortize(
            principalMinor: 100_000_000, annualRatePercent: 4.1, months: 360
        ))
        let monthly = Double(plan.monthlyPaymentMinor) / 100
        XCTAssertEqual(monthly, 4_831.98, accuracy: 50, "月供应接近标准按揭计算器的结果（实测 \(monthly)）")
        let totalInterest = Double(plan.totalInterestMinor) / 100
        XCTAssertEqual(totalInterest, 739_500, accuracy: 15_000, "总利息约 74 万（实测 \(totalInterest)）")
        XCTAssertEqual(plan.totalPaidMinor, plan.principalMinor + plan.totalInterestMinor)
    }

    func testZeroInterestLoan() throws {
        let plan = try XCTUnwrap(DebtEngine.amortize(principalMinor: 1_200_000, annualRatePercent: 0, months: 12))
        XCTAssertEqual(plan.monthlyPaymentMinor, 100_000, "零利率即本金均摊")
        XCTAssertEqual(plan.totalInterestMinor, 0)
    }

    func testInvalidInputsReturnNil() {
        XCTAssertNil(DebtEngine.amortize(principalMinor: 0, annualRatePercent: 4, months: 12))
        XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000, annualRatePercent: 4, months: 0))
        XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000, annualRatePercent: -1, months: 12))
    }

    /// 提前还款：月供不变 → 省利息 + 缩短期数，两者都应为正且量级合理。
    func testPrepaymentSavesInterestAndShortensTerm() throws {
        let outcome = try XCTUnwrap(DebtEngine.prepayment(
            principalMinor: 100_000_000, annualRatePercent: 4.1, months: 360,
            prepayMinor: 10_000_000, atMonth: 12
        ))
        XCTAssertGreaterThan(outcome.interestSavedMinor, 0)
        XCTAssertGreaterThan(outcome.monthsSaved, 12, "10 万提前还款在 30 年期房贷上应缩短一年以上")
        XCTAssertLessThan(outcome.afterPrepayment.months, outcome.baseline.months)
        XCTAssertLessThan(outcome.afterPrepayment.totalInterestMinor, outcome.baseline.totalInterestMinor)
        // 提前还款额越大，节省越多（单调性）
        let bigger = try XCTUnwrap(DebtEngine.prepayment(
            principalMinor: 100_000_000, annualRatePercent: 4.1, months: 360,
            prepayMinor: 20_000_000, atMonth: 12
        ))
        XCTAssertGreaterThan(bigger.interestSavedMinor, outcome.interestSavedMinor)
    }

    func testPrepaymentBeyondBalanceClosesLoan() throws {
        let outcome = try XCTUnwrap(DebtEngine.prepayment(
            principalMinor: 1_000_000, annualRatePercent: 4.1, months: 360,
            prepayMinor: 2_000_000, atMonth: 6
        ))
        XCTAssertEqual(outcome.afterPrepayment.months, 6, "一次还清后不再有后续期数")
        XCTAssertGreaterThan(outcome.interestSavedMinor, 0)
    }

    func testPayoffStrategiesDiffer() {
        let debts: [(name: String, balanceMinor: Int64, annualRatePercent: Double)] = [
            (name: "信用卡", balanceMinor: 500_000, annualRatePercent: 18.0),
            (name: "车贷", balanceMinor: 8_000_000, annualRatePercent: 4.5),
            (name: "花呗", balanceMinor: 200_000, annualRatePercent: 12.0),
        ]
        XCTAssertEqual(DebtEngine.payoffOrder(debts: debts, strategy: .avalanche),
                       ["信用卡", "花呗", "车贷"], "雪崩：先高利率")
        XCTAssertEqual(DebtEngine.payoffOrder(debts: debts, strategy: .snowball),
                       ["花呗", "信用卡", "车贷"], "雪球：先小额")
    }

    // MARK: 自然语言抽参

    func testParseMortgageQuestion() throws {
        let parsed = try XCTUnwrap(DebtEngine.parseLoanQuestion("房贷 100 万 30 年 4.1% 划算吗"))
        XCTAssertEqual(parsed.principalMinor, 100_000_000)
        XCTAssertEqual(parsed.months, 360)
        XCTAssertEqual(parsed.annualRatePercent ?? 0, 4.1, accuracy: 0.001)
    }

    func testParsePrepaymentQuestion() throws {
        let parsed = try XCTUnwrap(DebtEngine.parseLoanQuestion("房贷提前还 10 万能省多少利息"))
        XCTAssertEqual(parsed.prepayMinor, 10_000_000)
        XCTAssertNil(parsed.principalMinor, "提前还款问题里的金额不是本金")
    }

    func testParseRateInPoints() throws {
        let parsed = try XCTUnwrap(DebtEngine.parseLoanQuestion("贷款 20 万 5 年 3.85 个点"))
        XCTAssertEqual(parsed.months, 60)
        XCTAssertEqual(parsed.annualRatePercent ?? 0, 3.85, accuracy: 0.001)
    }

    func testParseReturnsNilWhenNoAmount() {
        XCTAssertNil(DebtEngine.parseLoanQuestion("房贷划算吗"), "没有金额就不是贷款计算问题")
    }
}

// MARK: 确定性问答（离线可用）

extension DebtEngineTests {
    func testDebtAnswerForMortgageQuestion() throws {
        let answer = try XCTUnwrap(AskEngine.debtAnswer(question: "房贷 100 万 30 年 4.1% 每月还多少"))
        XCTAssertTrue(answer.headline.contains("月供"), "实际：\(answer.headline)")
        XCTAssertEqual(answer.keyMetrics.count, 2)
        XCTAssertFalse(answer.calculations.isEmpty, "必须给出计算口径")
    }

    /// 参数不全时明说缺什么，绝不用假设利率算出漂亮数字。
    func testDebtAnswerAsksForMissingParameters() throws {
        let answer = try XCTUnwrap(AskEngine.debtAnswer(question: "房贷 100 万怎么还"))
        XCTAssertTrue(answer.headline.contains("还需要你补"), "实际：\(answer.headline)")
        XCTAssertTrue(answer.headline.contains("期限"), "应指明缺期限")
        XCTAssertTrue(answer.headline.contains("利率"), "应指明缺利率")
        XCTAssertTrue(answer.keyMetrics.isEmpty, "不给不可信的数字")
    }

    func testDebtAnswerForPrepayment() throws {
        let answer = try XCTUnwrap(AskEngine.debtAnswer(question: "房贷 100 万 30 年 4.1% 提前还 10 万能省多少"))
        XCTAssertTrue(answer.headline.contains("节省利息") || answer.headline.contains("可省利息"), "实际：\(answer.headline)")
        XCTAssertTrue(answer.caveats.joined().contains("第 12 个月"), "假设必须写在明面上")
    }

    func testNonDebtQuestionReturnsNil() {
        XCTAssertNil(AskEngine.debtAnswer(question: "这个月花了多少"))
    }

    // MARK: 畸形参数不能崩（参数来自模型/注入）

    /// `annualRatePercent >= 0` 对 `+inf` 成立 → 旧实现会推出 NaN，然后 `Int64(NaN)` **trap**。
    /// 实测崩溃：`Fatal error: Double value cannot be converted to Int64 because it is either
    /// infinite or NaN`。这些参数可以由模型输出（甚至小票文本注入）带到，所以必须被拒绝。
    func testAmortizeRejectsNonFiniteRate() {
        for rate in [Double.infinity, -Double.infinity, Double.nan] {
            XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000_000, annualRatePercent: rate, months: 360),
                         "利率 \(rate) 必须被拒绝，而不是算出 NaN 再崩")
        }
    }

    /// 天文数字利率同样要拒（会推出 inf 金额）。
    func testAmortizeRejectsAbsurdRate() {
        XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000_000, annualRatePercent: 1e12, months: 360))
        XCTAssertNotNil(DebtEngine.amortize(principalMinor: 100_000_000, annualRatePercent: 4.1, months: 360),
                        "正常利率不能被误伤")
    }

    /// 期限上限：挡住 `months = 1_000_000_000` 让逐期循环卡死。
    func testAmortizeRejectsAbsurdTerm() {
        XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000_000, annualRatePercent: 4.1, months: 1_000_000_000))
        XCTAssertNotNil(DebtEngine.amortize(principalMinor: 100_000_000, annualRatePercent: 4.1,
                                            months: DebtEngine.maxMonths), "上限本身应当允许")
        XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000_000, annualRatePercent: 4.1,
                                         months: DebtEngine.maxMonths + 1))
    }

    /// 零利率是合法的（本金 ÷ 期数），别被 isFinite 校验误伤。
    func testZeroRateStillWorks() throws {
        let plan = try XCTUnwrap(DebtEngine.amortize(principalMinor: 120_000, annualRatePercent: 0, months: 12))
        XCTAssertEqual(plan.monthlyPaymentMinor, 10_000)
        XCTAssertEqual(plan.totalInterestMinor, 0)
    }
}
