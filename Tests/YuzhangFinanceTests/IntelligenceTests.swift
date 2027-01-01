import XCTest
import YuzhangDomain
@testable import YuzhangFinance

// 财务智能引擎测试：所有数字必须来自确定性计算（Golden 语义，LLM 不参与）。

final class IntelligenceTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }

    /// 2026-10-20（月中）
    private var reference: Date {
        calendar.date(from: DateComponents(year: 2026, month: 10, day: 20, hour: 12))!
    }

    private func expense(_ yuan: Int64, day: Int, category: CategoryID? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: .expense,
            amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 12))!,
            categoryID: category,
            source: .manual
        )
    }

    /// 显式指定月份的支出（避免月份边界重叠污染夹具）。
    private func expenseMonth(_ yuan: Int64, month: Int, day: Int, category: CategoryID? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: .expense,
            amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: calendar.date(from: DateComponents(year: 2026, month: month, day: day, hour: 12))!,
            categoryID: category,
            source: .manual
        )
    }

    private func income(_ yuan: Int64, day: Int) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: .income,
            amount: Money(unchecked: yuan * 100, currency: cny),
            occurredAt: calendar.date(from: DateComponents(year: 2026, month: 10, day: day, hour: 9))!,
            source: .manual
        )
    }

    // MARK: Cashflow

    func testCashflowExcludesTransferAndNettsRefund() {
        let cat = CategoryID()
        let transactions = [
            income(10_000, day: 1),
            expense(2_000, day: 5, category: cat),
            expense(500, day: 6, category: cat),
            Transaction(
                accountID: AccountID(), destinationAccountID: AccountID(),
                type: .transfer, amount: Money(unchecked: 999 * 100, currency: cny),
                occurredAt: reference, source: .manual
            ),
            Transaction(
                accountID: AccountID(),
                type: .refund, amount: Money(unchecked: 100 * 100, currency: cny),
                occurredAt: reference, source: .manual
            ),
        ]
        let period = DateInterval(start: calendar.date(from: DateComponents(year: 2026, month: 10, day: 1))!, duration: 30 * 86_400)
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: cny)
        XCTAssertEqual(flow.incomeMinor, 1_000_000)
        XCTAssertEqual(flow.expenseMinor, 2_400 * 100) // 2000 + 500 - 100 退款冲减
        XCTAssertEqual(flow.netMinor, (10_000 - 2_400) * 100)
    }

    // MARK: Baseline + Contribution（period normalization）

    func testBaselineComparisonNormalizesByDays() {
        let now = reference
        // 当前窗口：10-12 → 10-20（8 天，8×1250 元）；基线窗口：9-12 → 10-12（30 天，30×1000 元）
        let current = DateInterval(start: now.addingTimeInterval(-8 * 86_400), duration: 8 * 86_400)
        let baseline = DateInterval(start: now.addingTimeInterval(-38 * 86_400), duration: 30 * 86_400)
        var transactions: [Transaction] = []
        for day in 12...30 { transactions.append(expenseMonth(1_000, month: 9, day: day)) }
        for day in 1...11 { transactions.append(expense(1_000, day: day)) }
        for day in 12...19 { transactions.append(expense(1_250, day: day)) }

        let comparison = SpendingEngine.compareWithBaseline(
            transactions: transactions, current: current, baseline: baseline, currency: cny
        )
        XCTAssertNotNil(comparison)
        // 当前 8 天日均 1,250 元，折算 30 天 = 37,500 vs 基线 30,000 → +25%
        let dailyMinor: Int64 = 10_000 * 100
        let baselineTotal: Int64 = 30_000 * 100
        let normalizedTotal: Int64 = (dailyMinor * 30) / 8
        let expectedPercent: Double = Double(normalizedTotal - baselineTotal) / Double(baselineTotal) * 100
        XCTAssertEqual(comparison?.currentMinor ?? 0, dailyMinor)
        XCTAssertEqual(comparison?.normalizedCurrentMinor ?? 0, normalizedTotal)
        XCTAssertEqual(comparison?.deltaPercent ?? 0, expectedPercent, accuracy: 0.5)
    }

    func testBaselineInsufficientDataReturnsNil() {
        let now = reference
        let current = DateInterval(start: now.addingTimeInterval(-8 * 86_400), duration: 8 * 86_400)
        let baseline = DateInterval(start: now.addingTimeInterval(-38 * 86_400), duration: 30 * 86_400)
        // 基线区间没有数据 → 不下结论
        let comparison = SpendingEngine.compareWithBaseline(
            transactions: [expense(1_000, day: 15)], current: current, baseline: baseline, currency: cny
        )
        XCTAssertNil(comparison)
    }

    func testContributionShares() {
        let dining = CategoryID()
        let travel = CategoryID()
        var transactions: [Transaction] = []
        // 基线（9 月整月）：餐饮每天 100 元
        for day in 1...28 { transactions.append(expenseMonth(100, month: 9, day: day, category: dining)) }
        // 当前（10-12 → 10-19）：餐饮 8×100 + 旅行 400（旅行是唯一增量）
        for day in 12...19 { transactions.append(expense(100, day: day, category: dining)) }
        transactions.append(expense(400, day: 15, category: travel))

        let current = DateInterval(start: reference.addingTimeInterval(-8 * 86_400), duration: 8 * 86_400)
        let baseline = DateInterval(start: reference.addingTimeInterval(-38 * 86_400), duration: 30 * 86_400)
        let categories = [
            CategoryRecord(id: dining, name: "餐饮"),
            CategoryRecord(id: travel, name: "旅行"),
        ]
        let slices = SpendingEngine.contribution(
            transactions: transactions, categories: categories, current: current, baseline: baseline, currency: cny
        )
        // **基线必须按同长度折算后再比**（8 天 vs 30 天不能直接相减）。
        // 这条断言原先写的是"餐饮下降、只有旅行是正贡献"，那其实是假象：
        // 8 天的餐饮总额(800)当然小于 30 天的(1700)，直接相减每类都会变负，
        // 于是归因榜永远只有一个"新出现的分类"——而 headline 却写着"按日均折算"，自相矛盾。
        // 折算后：餐饮 = 800 − 1700×8/30 ≈ 800 − 453 = +347；旅行 = +400。
        XCTAssertEqual(slices.count, 2, "折算后餐饮也是正贡献（花得比平时快）")
        XCTAssertEqual(slices.first?.categoryName, "旅行", "按增量降序：旅行 400 > 餐饮 347")
        XCTAssertEqual(slices.first?.deltaMinor, 400 * 100)
        XCTAssertEqual(slices.last?.categoryName, "餐饮")
        XCTAssertEqual(slices.last?.deltaMinor ?? 0, 34_700, accuracy: 100)
        let total = slices.reduce(0.0) { $0 + $1.sharePercent }
        XCTAssertEqual(total, 100, accuracy: 0.1, "各分类贡献占比之和应为 100%")
    }

    // MARK: Safe-to-Spend（唯一公式）

    func testSafeToSpendExactWhenAllInputsPresent() {
        let estimate = SafeToSpendEngine.compute(SafeToSpendInput(
            availableCashMinor: 100_000,
            reliableExpectedIncomeMinor: 50_000,
            expectedObligationsMinor: 30_000,
            requiredGoalContributionMinor: 10_000,
            minimumCashBufferMinor: 20_000,
            riskAdjustmentMinor: 5_000
        ))
        let expectedEstimate: Int64 = 100_000 + 50_000 - 30_000 - 10_000 - 20_000 - 5_000
        XCTAssertEqual(estimate, .exact(expectedEstimate))
    }

    func testSafeToSpendApproximateWhenPartial() {
        let estimate = SafeToSpendEngine.compute(SafeToSpendInput(
            availableCashMinor: 100_000,
            minimumCashBufferMinor: 20_000
        ))
        XCTAssertEqual(estimate, .approximate(80_000))
    }

    func testSafeToSpendInsufficientWithoutCash() {
        let estimate = SafeToSpendEngine.compute(SafeToSpendInput(
            reliableExpectedIncomeMinor: 50_000,
            minimumCashBufferMinor: 20_000
        ))
        XCTAssertEqual(estimate, .insufficientData)
    }

    // MARK: Forecast

    func testForecastRunRate() {
        var transactions: [Transaction] = []
        // 20 笔各 1,000 元，全部落在 30 天回看窗口内（首笔距今 20 天 ≥ 7 天冷启动线）
        for offset in 1...20 {
            let date = reference.addingTimeInterval(Double(-offset) * 86_400)
            transactions.append(Transaction(
                accountID: AccountID(),
                type: .expense,
                amount: Money(unchecked: 100_000, currency: cny),
                occurredAt: date,
                source: .manual
            ))
        }
        let forecast = ForecastEngine.expenseForecast(
            transactions: transactions, reference: reference, lookbackDays: 30, days: 30, currency: cny
        )
        XCTAssertNotNil(forecast)
        // p50 ≈ **观察到的日均** × 30 = 30,000 元（20 天每天 ¥1,000，按同一节奏外推 30 天）。
        // 曾经的期望是 20,000 元——那是把"回看窗口里的 30 天"当分母，
        // 于是用户**还没开始记账的那 10 天**被当成零消费，把预测系统性压低了 1/3。
        // 现在的口径与"日均消费"一致：只按确实记过账的窗口算（见 ForecastHonestyTests）。
        // 蒙特卡洛采样 + 截断偏差容忍 ±10%；seed 由输入派生 → 同一账本结果完全一致（ForecastReplayTests）。
        XCTAssertEqual(forecast?.p50Minor ?? 0, 3_000_000, accuracy: 300_000)
        XCTAssertLessThanOrEqual(forecast!.p10Minor, forecast!.p50Minor)
        XCTAssertLessThanOrEqual(forecast!.p50Minor, forecast!.p90Minor)
    }

    func testForecastColdStartReturnsNil() {
        // 唯一一笔在 2 天前 → 冷启动不出预测
        let recent = Transaction(
            accountID: AccountID(),
            type: .expense,
            amount: Money(unchecked: 10_000, currency: cny),
            occurredAt: reference.addingTimeInterval(-2 * 86_400),
            source: .manual
        )
        let forecast = ForecastEngine.expenseForecast(
            transactions: [recent], reference: reference, currency: cny
        )
        XCTAssertNil(forecast)
    }

    // MARK: Goal

    func testGoalOnTrackAndOffTrack() {
        let start = calendar.date(from: DateComponents(year: 2026, month: 10, day: 1))!
        let deadline = calendar.date(from: DateComponents(year: 2026, month: 12, day: 31))!
        let goal = GoalDefinition(
            name: "存 3 万", targetMinor: 3_000_000, currency: cny,
            deadline: deadline, createdAt: start
        )
        // 19 天净存 19,000 → 日均 1000 元，月度 ~30,000 ≥ 需要的 ~16,000/月 → onTrack
        var transactions: [Transaction] = [income(20_000, day: 1)]
        transactions.append(expense(1_000, day: 5))
        let onTrack = GoalEngine.progress(goal: goal, transactions: transactions, reference: reference)
        XCTAssertEqual(onTrack.status, .onTrack)

        // 净存仅 500 → offTrack
        let offTrack = GoalEngine.progress(
            goal: goal,
            transactions: [income(1_500, day: 1), expense(1_000, day: 5)],
            reference: reference
        )
        XCTAssertEqual(offTrack.status, .offTrack)
    }

    func testGoalInsufficientDuringColdStart() {
        let start = reference.addingTimeInterval(-2 * 86_400)
        let goal = GoalDefinition(
            name: "新目标", targetMinor: 1_000_000, currency: cny,
            deadline: reference.addingTimeInterval(90 * 86_400), createdAt: start
        )
        let progress = GoalEngine.progress(goal: goal, transactions: [], reference: reference)
        XCTAssertEqual(progress.status, .insufficientData) // <7 天冷启动
    }

    // MARK: Ask 语账 v0

    func testAskWhySpendingMore() {
        var transactions: [Transaction] = []
        // 基线（AskEngine 口径：7月1日→10月1日，92 天）：每天 1,000 元
        for day in 1...31 { transactions.append(expenseMonth(1_000, month: 7, day: day)) }
        for day in 1...31 { transactions.append(expenseMonth(1_000, month: 8, day: day)) }
        for day in 1...30 { transactions.append(expenseMonth(1_000, month: 9, day: day)) }
        // 当前（10-12 → 10-19，8 天 × 4,000 元，日均 4,000 > 基线日均 1,000）
        for day in 12...19 { transactions.append(expense(4_000, day: day)) }
        let context = AskContext(transactions: transactions, categories: [], currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        let answer = AskEngine.answer("我这个月为什么花这么多？", context: context, reference: reference, calendar: calendar)
        XCTAssertEqual(answer.intent, .whySpendingMore)
        XCTAssertTrue(answer.headline.contains("高"), "headline: \(answer.headline)")
        XCTAssertFalse(answer.calculations.isEmpty, "必须给出计算口径（INV-16）")
        XCTAssertFalse(answer.caveats.isEmpty, "必须标注相关性≠因果")
    }

    func testAskHonestInsufficientData() {
        let context = AskContext(transactions: [], categories: [], currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        let answer = AskEngine.answer("为什么花这么多", context: context, reference: reference, calendar: calendar)
        XCTAssertTrue(answer.headline.contains("无法可靠") || answer.headline.contains("数据"))
    }

    func testAskRouteAndSummary() {
        XCTAssertEqual(AskEngine.route("我这个月花了多少"), .howMuchSpent)
        XCTAssertEqual(AskEngine.route("收入多少"), .howMuchIncome)
        var transactions: [Transaction] = [income(5_000, day: 1), expense(1_200, day: 3)]
        let context = AskContext(transactions: transactions, categories: [], currency: cny, timeZone: TimeZone(identifier: "Asia/Shanghai")!)
        let answer = AskEngine.answer("本月结余多少", context: context, reference: reference, calendar: calendar)
        XCTAssertEqual(answer.intent, .netFlow)
        XCTAssertEqual(answer.keyMetrics.first?.valueMinor, (5_000 - 1_200) * 100)
    }
}

// MARK: Safe-to-Spend 唯一口径（首页 / Siri / Agent 共用同一装配）

extension IntelligenceTests {
    /// 装配器必须把 6 项输入都从账本推导出来（任何一处缺失都会让"还能花多少"失真）。
    func testSharedBuilderDerivesAllSixInputs() throws {
        let cash = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 3_000_000)
        let income = Transaction(accountID: cash.id, type: .income,
                                 amount: Money(unchecked: 1_500_000, currency: cny),
                                 occurredAt: Date().addingTimeInterval(-3 * 86_400), source: .manual)
        var txs = [income]
        for day in 1...20 {
            txs.append(Transaction(accountID: cash.id, type: .expense,
                                   amount: Money(unchecked: 20_000, currency: cny),
                                   occurredAt: Date().addingTimeInterval(-Double(day) * 86_400), source: .manual))
        }
        let goal = GoalDefinition(name: "旅行", targetMinor: 1_000_000, currency: cny,
                                  deadline: nil, createdAt: Date().addingTimeInterval(-30 * 86_400))
        // 可用现金来自账本重放快照（P0-3）：这里给一份只含期初余额的快照
        let snapshot = try? FinancialSnapshotBuilder.build(
            accounts: [cash], events: [], ledgerVersion: 0
        )
        let input = SafeToSpendInputBuilder.build(
            transactions: txs, accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [goal],
            bufferMinor: 500_000, reference: Date(), currency: cny, snapshot: snapshot
        )
        XCTAssertGreaterThan(input.availableCashMinor ?? 0, Int64(0), "可用现金（现金类账户 + 本月净流）")
        XCTAssertEqual(input.minimumCashBufferMinor ?? 0, Int64(500_000), "现金缓冲来自宪法")
        XCTAssertNotNil(input.riskAdjustmentMinor, "风险调整（本月剩余天的日常消费）")
        // 无截止日期的目标不产生"月供"（GoalEngine 只在有 deadline 时计算）——
        // 这是刻意的：没有期限就不该编出一个每月要存多少
        XCTAssertNil(input.requiredGoalContributionMinor, "无期限 → 无月供（不编造）")
    }

    /// 有期限的目标才产生月供，且会真实扣减可放心使用。
    func testBuilderIncludesGoalMonthlyWhenDeadlineExists() throws {
        let cash = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 3_000_000)
        let goal = GoalDefinition(
            name: "旅行", targetMinor: 1_200_000, currency: cny,
            deadline: Date().addingTimeInterval(90 * 86_400),
            createdAt: Date().addingTimeInterval(-30 * 86_400)
        )
        let snapshot = try? FinancialSnapshotBuilder.build(
            accounts: [cash], events: [], ledgerVersion: 0
        )
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [goal],
            bufferMinor: nil, reference: Date(), currency: cny, snapshot: snapshot
        )
        let monthly = try XCTUnwrap(input.requiredGoalContributionMinor)
        XCTAssertGreaterThan(monthly, 0, "有期限 → 月供为正")
        XCTAssertEqual(monthly, 400_000, accuracy: 20_000, "¥12,000 / 3 个月 ≈ ¥4,000/月")
    }

    /// 无收入数据时不得凭空给出"可靠预期收入"。
    func testBuilderOmitsUnreliableExpectedIncome() {
        let cash = Account(name: "现金", type: .cash, currency: cny, initialBalanceMinor: 1_000_000)
        let input = SafeToSpendInputBuilder.build(
            transactions: [], accounts: [cash], categories: [],
            recurring: [], incomeModel: nil, goals: [], bufferMinor: nil,
            reference: Date(), currency: cny
        )
        XCTAssertNil(input.reliableExpectedIncomeMinor)
        XCTAssertNil(input.expectedObligationsMinor)
        XCTAssertNil(input.riskAdjustmentMinor, "没有消费记录时不做风险调整（不假精确）")
    }
}

// MARK: Safe-to-Spend 解释（结果为 0/负时必须说明原因）

extension IntelligenceTests {
    /// 被扣减项吃光时必须能说清"是什么吃掉了额度"（否则净值与额度看起来矛盾）。
    func testExplanationNamesDeductionsWhenClamped() throws {
        let input = SafeToSpendInput(
            availableCashMinor: 1_747_350,          // ¥17,473.50
            reliableExpectedIncomeMinor: nil,
            expectedObligationsMinor: nil,
            requiredGoalContributionMinor: 1_208_900,  // ¥12,089 目标月供
            minimumCashBufferMinor: 1_000_000,        // ¥10,000 现金底线
            riskAdjustmentMinor: 121_280              // ¥1,212.80 本月剩余日常
        )
        let explanation = SafeToSpendEngine.explain(input)
        XCTAssertTrue(explanation.isClamped, "原始值为负 → 被截断")
        XCTAssertLessThan(explanation.rawMinor, 0)
        XCTAssertEqual(explanation.deductions.count, 3)
        XCTAssertEqual(explanation.largest?.label, "目标月供", "最大扣减项应排第一")
        XCTAssertEqual(explanation.largest?.minor, 1_208_900)
    }

    /// 额度充足时不应触发"已优先留出"提示。
    func testExplanationNotClampedWhenAffordable() throws {
        let input = SafeToSpendInput(
            availableCashMinor: 10_000_000, reliableExpectedIncomeMinor: 1_500_000,
            expectedObligationsMinor: 300_000, requiredGoalContributionMinor: 500_000,
            minimumCashBufferMinor: 1_000_000, riskAdjustmentMinor: 200_000
        )
        let explanation = SafeToSpendEngine.explain(input)
        XCTAssertFalse(explanation.isClamped)
        XCTAssertGreaterThan(explanation.rawMinor, 0)
        XCTAssertEqual(explanation.deductions.count, 4, "扣减项照旧列出（供解释），只是未被截断")
    }

    /// 零值扣减项不列出（不制造"留出了 ¥0"这种噪音）。
    func testExplanationOmitsZeroDeductions() {
        let input = SafeToSpendInput(availableCashMinor: 5_000_000, minimumCashBufferMinor: 0)
        let explanation = SafeToSpendEngine.explain(input)
        XCTAssertTrue(explanation.deductions.isEmpty)
    }
}
