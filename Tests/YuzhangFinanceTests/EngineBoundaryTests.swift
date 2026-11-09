import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 轮 23–26：**引擎边界**（金额拆分容差 / 债务 / 预算 / 情景推演）。
/// 这些是用户会踩到、但既有测试只覆盖"正常值"的边界。
final class EngineBoundaryTests: XCTestCase {
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private var ref: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    // MARK: - 轮 23：分类拆分的容差与尾差

    /// 1 分容差是**算术必然**（按比例分 3 份必有舍入），不是数据错误。
    func testSplitConsistencyAllowsOneCentRounding() {
        let a = CategoryID(), b = CategoryID(), c = CategoryID()
        let splits = [
            CategorySplit(categoryID: a, amountMinor: 3_333),
            CategorySplit(categoryID: b, amountMinor: 3_333),
            CategorySplit(categoryID: c, amountMinor: 3_333),
        ]
        XCTAssertTrue(
            CategorySplitRule.isConsistent(splits: splits, transactionTotalMinor: 10_000),
            "合计差 1 分是舍入，不是错误"
        )
        XCTAssertFalse(
            CategorySplitRule.isConsistent(splits: splits, transactionTotalMinor: 10_100),
            "差 100 分不是舍入，必须判为不一致"
        )
    }

    /// 尾差吸收到**最大的一份**，但**只吸收 ≤1 分**的舍入差——
    /// 差额更大就原样返回、交由 `isConsistent` 判否（"拿不准宁可不拆"）。
    func testResidualAbsorptionOnlyHandlesRounding() {
        let a = CategoryID(), b = CategoryID(), c = CategoryID()
        // 10000 / 3 = 3333 + 3333 + 3333 = 9999 → 差 1 分（算术必然）
        let rounding = [
            CategorySplit(categoryID: a, amountMinor: 3_333),
            CategorySplit(categoryID: b, amountMinor: 3_333),
            CategorySplit(categoryID: c, amountMinor: 3_333),
        ]
        let balanced = CategorySplitRule.balancingResidual(
            splits: rounding, transactionTotalMinor: 10_000
        )
        XCTAssertEqual(balanced.reduce(0) { $0 + $1.amountMinor }, 10_000, "1 分尾差被吸收后必须严格相等")
        XCTAssertEqual(balanced.filter { $0.amountMinor == 3_334 }.count, 1, "只调最大的一份（各份相等时取其一）")

        // 差 500 分不是舍入（是读错了条目）→ 不硬凑，原样返回
        let wrong = [
            CategorySplit(categoryID: a, amountMinor: 9_000),
            CategorySplit(categoryID: b, amountMinor: 500),
        ]
        let untouched = CategorySplitRule.balancingResidual(
            splits: wrong, transactionTotalMinor: 10_000
        )
        XCTAssertEqual(untouched.map(\.amountMinor), [9_000, 500], "超过容差不得硬凑（宁可不拆）")
        XCTAssertFalse(
            CategorySplitRule.isConsistent(splits: untouched, transactionTotalMinor: 10_000),
            "硬凑不了就必须判为不一致，让调用方退回单一分类"
        )
    }

    /// 空拆分与负份额：按设计判否（空 = 没有拆分，清空走 `saveCategorySplits([])` 入口）。
    func testSplitEdgeInputs() {
        XCTAssertFalse(
            CategorySplitRule.isConsistent(splits: [], transactionTotalMinor: 0),
            "空拆分不算一致（调用方据此走不拆分支）"
        )
        let only = [CategorySplit(categoryID: CategoryID(), amountMinor: 10_000)]
        XCTAssertTrue(CategorySplitRule.isConsistent(splits: only, transactionTotalMinor: 10_000))
        let negative = [CategorySplit(categoryID: CategoryID(), amountMinor: -100)]
        XCTAssertFalse(
            CategorySplitRule.isConsistent(splits: negative, transactionTotalMinor: 10_000),
            "负的份额不是拆分（金额恒正）"
        )
    }

    // MARK: - 轮 24：债务引擎边界

    /// 0 利率：月供 = 本金 / 期数，总利息 0（不能除出 NaN/负利息）。
    func testZeroRateAmortizationIsExact() throws {
        let plan = try XCTUnwrap(DebtEngine.amortize(
            principalMinor: 120_000, annualRatePercent: 0, months: 12
        ))
        XCTAssertEqual(plan.monthlyPaymentMinor, 10_000)
        XCTAssertEqual(plan.totalInterestMinor, 0, "0 利率不得产生利息")
    }

    /// 非法输入必须返回 nil（不猜、不崩）：0 本金 / 0 期数 / 超长期数。
    func testAmortizeRejectsInvalidInputs() {
        XCTAssertNil(DebtEngine.amortize(principalMinor: 0, annualRatePercent: 4, months: 12))
        XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000, annualRatePercent: 4, months: 0))
        XCTAssertNil(DebtEngine.amortize(principalMinor: 100_000, annualRatePercent: 4, months: 10_000),
                     "超长期数（> 上限）必须拒绝而不是算出一个假月供")
        XCTAssertNil(DebtEngine.amortize(principalMinor: -1, annualRatePercent: 4, months: 12))
    }

    /// 提前还款省下的利息：不可能为负（还得多不可能"更贵"），且不超过总利息。
    func testPrepaymentSavingIsBounded() throws {
        let plan = try XCTUnwrap(DebtEngine.amortize(
            principalMinor: 3_000_000, annualRatePercent: 4.9, months: 360
        ))
        let outcome = try XCTUnwrap(DebtEngine.prepayment(
            principalMinor: 3_000_000, annualRatePercent: 4.9, months: 360,
            prepayMinor: 100_000, atMonth: 12
        ))
        XCTAssertGreaterThanOrEqual(outcome.interestSavedMinor, 0)
        XCTAssertLessThanOrEqual(outcome.interestSavedMinor, plan.totalInterestMinor)
        XCTAssertGreaterThanOrEqual(outcome.monthsSaved, 0)
    }

    // MARK: - 轮 25：预算引擎边界

    private func tx(_ minor: Int64, category: CategoryID, at date: Date) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: date, categoryID: category, source: .manual
        )
    }

    /// 只返回**设了预算的分类**；超支状态与已用比例自洽；退款冲减已用。
    func testBudgetStatusesOnlyIncludeConfiguredBudgetsAndNetOfRefunds() {
        let dining = CategoryID(), shopping = CategoryID()
        let categories = [
            CategoryRecord(id: dining, name: "餐饮"),
            CategoryRecord(id: shopping, name: "购物"),
        ]
        let day = calendar.date(byAdding: .day, value: -2, to: ref)!
        let txs = [
            tx(60_000, category: dining, at: day),
            Transaction(accountID: AccountID(), type: .refund,
                        amount: Money(unchecked: 10_000, currency: .cny),
                        occurredAt: day, categoryID: dining, source: .manual),
            tx(5_000, category: shopping, at: day),
        ]
        let statuses = BudgetEngine.statuses(
            transactions: txs, categories: categories,
            budgets: [CategoryBudget(categoryID: dining, monthlyMinor: 50_000)],
            reference: ref, currency: .cny, calendar: calendar
        )
        XCTAssertEqual(statuses.count, 1, "没设预算的购物不该出现在预算状态里")
        XCTAssertEqual(statuses.first?.spentMinor, 50_000, "已用 = 支出 − 退款（不能重复算退款）")
        XCTAssertEqual(statuses.first?.remainingMinor, 0)
        XCTAssertEqual(statuses.first?.overMinor, 0, "刚好用完不算超支")
    }

    // MARK: - 轮 26：情景推演边界

    private func view(_ txs: [Transaction]) throws -> VerifiedLedgerView {
        try XCTUnwrap(VerifiedLedgerView(
            accounts: [], transactions: txs, events: [], categories: [],
            beneficiaryTags: [], ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
            integrity: .clean
        ))
    }

    /// delta = 0 的推演：结果应与基线一致（不是"没有结果"）。
    func testZeroDeltaScenarioEchoesBaseline() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000)
        let txs = [Transaction(accountID: account.id, type: .expense,
                               amount: Money(unchecked: 1_000, currency: .cny),
                               occurredAt: ref.addingTimeInterval(-86_400), source: .manual)]
        let v = try XCTUnwrap(VerifiedLedgerView(
            accounts: [account], transactions: txs, events: [], categories: [],
            beneficiaryTags: [], ledgerVersion: 1, ledgerGeneration: 0, analysisVersion: 0,
            integrity: .clean
        ))
        let result = ScenarioEngine.simulate(
            question: ScenarioQuestion(monthlyExpenseDeltaMinor: 0, horizonDays: 30),
            view: v, goals: [], bufferMinor: 0, reference: ref,
            currency: .cny, availableCashMinor: 100_000
        )
        let result2 = try XCTUnwrap(result, "零 delta 也必须给出（等于基线）的结果")
        XCTAssertEqual(result2.scenarioMinimumCashMinor, result2.baseMinimumCashMinor)
        XCTAssertEqual(result2.scenarioEndCashMinor, result2.baseEndCashMinor)
    }
}
