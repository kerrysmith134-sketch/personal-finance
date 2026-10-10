import XCTest
import YuzhangDomain
import YuzhangProduct
@testable import YuzhangFinance

/// 第六批：场景/决策的不变量、金额呈现、信任层证据。
///
/// 这三块对应三条**冻结规格里的红线**：
///   · Scenario 永不写账本（INV-06）——推演再大胆也不能污染真实数据；
///   · Recommendation ≠ Authorization，"不买"必须永远是一个正式选项（INV-13）；
///   · 任何给出的数字必须能追溯到账本、口径必须写出来（INV-16）。
/// 另外把"钱怎么显示"也锁住：用户对金额的呈现最敏感，`¥-15` 这种就属于不该出现的样子。
final class ScenarioDecisionAndMoneyTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()
    private let cny = CurrencyCode.cny
    private lazy var reference: Date = calendar.date(from: DateComponents(
        year: 2026, month: 10, day: 20, hour: 15
    ))!

    private func account(_ type: AccountType, _ balance: Int64) -> Account {
        Account(name: "账户", type: type, currency: cny, initialBalanceMinor: balance)
    }

    private func tx(_ minor: Int64, daysAgo: Int, type: TransactionType = .expense) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: calendar.date(byAdding: .day, value: -daysAgo, to: reference)!,
            source: .manual
        )
    }

    // MARK: - 场景推演（INV-06：隔离，纯函数）

    /// 推演是纯函数：同样的输入跑两次结果必须一致（不依赖内部状态、不写任何东西）。
    func testScenarioIsPure() {
        let transactions = (1...40).map { tx(20_000, daysAgo: $0) }   // 过去 40 天每天 ¥200
        let accounts = [account(.bank, 5_000_00)]
        let question = ScenarioQuestion(monthlyExpenseDeltaMinor: 100_000, horizonDays: 30)

        let first = ScenarioEngine.simulate(
            question: question, transactions: transactions, accounts: accounts, goals: [],
            bufferMinor: 1_000_00, reference: reference, currency: cny
        )
        let second = ScenarioEngine.simulate(
            question: question, transactions: transactions, accounts: accounts, goals: [],
            bufferMinor: 1_000_00, reference: reference, currency: cny
        )
        XCTAssertEqual(first, second, "同样输入必须得到同样结果（纯函数，不依赖隐藏状态）")
        XCTAssertEqual(transactions.count, 40, "推演不能改动输入（值语义 + 无副作用）")
    }

    /// 多花钱的假设必须让现金路径变差（方向不能反）。
    func testScenarioDirectionIsSane() {
        let transactions = (1...40).map { tx(20_000, daysAgo: $0) }
        let accounts = [account(.bank, 5_000_00)]

        let spendMore = ScenarioEngine.simulate(
            question: ScenarioQuestion(monthlyExpenseDeltaMinor: 300_000, horizonDays: 30),
            transactions: transactions, accounts: accounts, goals: [],
            bufferMinor: 1_000_00, reference: reference, currency: cny
        )
        let result = try? XCTUnwrap(spendMore)
        XCTAssertNotNil(result)
        XCTAssertLessThanOrEqual(result!.scenarioEndCashMinor, result!.baseEndCashMinor,
                                 "每月多花 3000，30 天后现金不能比原来多")
    }

    /// 省钱的假设必须让现金路径变好。
    func testSavingScenarioImprovesCash() {
        let transactions = (1...40).map { tx(20_000, daysAgo: $0) }
        let accounts = [account(.bank, 5_000_00)]
        let save = ScenarioEngine.simulate(
            question: ScenarioQuestion(monthlyExpenseDeltaMinor: -100_000, horizonDays: 30),   // 少花 1000
            transactions: transactions, accounts: accounts, goals: [],
            bufferMinor: 1_000_00, reference: reference, currency: cny
        )
        let result = try? XCTUnwrap(save)
        XCTAssertNotNil(result)
        XCTAssertGreaterThanOrEqual(result!.scenarioEndCashMinor, result!.baseEndCashMinor)
    }

    // MARK: - 决策（INV-13：No-Action 必须存在）

    private func decide(
        _ question: String,
        balance: Int64 = 5_000_00,
        buffer: Int64? = 1_000_00,
        observedDays: Int = 120
    ) -> DecisionAnswer {
        let transactions = (1...min(observedDays, 120)).map { tx(20_000, daysAgo: $0) }
        return DecisionEngine.evaluate(
            question: question,
            transactions: transactions,
            accounts: [account(.bank, balance)],
            recurring: [], constitutionBufferMinor: buffer,
            reference: reference, currency: cny, timeZone: calendar.timeZone
        )
    }

    /// 「不买」必须永远是一个正式选项——只给"买"的建议是不合格的。
    /// 它的判定是**刻意**的：买得起时中性；买不起时推荐（不买就是最好的选择）。
    func testNoActionOptionAlwaysExists() {
        for question in ["能不能买 ¥3,000 的电脑", "能不能买 ¥100,000 的车", "该不该买 ¥500 的鞋"] {
            let answer = decide(question)
            let noAction = answer.options.filter(\.isNoAction)
            XCTAssertEqual(noAction.count, 1, "「\(question)」应有且仅有一个 No-Action 选项")
            XCTAssertNotEqual(noAction.first?.verdict, .infeasible, "「不买」永远不可能是「不可行」")
        }
    }

    /// 买得起时「不买」保持中性；买不起时才推荐它（推荐"不买"是产品立场，但要讲条件）。
    func testNoActionVerdictFollowsAffordability() {
        let affordable = decide("能不能买 ¥3,000 的电脑", balance: 50_000_00)
            .options.first { $0.isNoAction }
        XCTAssertEqual(affordable?.verdict, .neutral, "买得起时不买只是中性选项")

        let unaffordable = decide("能不能买 ¥3,000 的电脑", balance: 5_000_00)
            .options.first { $0.isNoAction }
        XCTAssertEqual(unaffordable?.verdict, .recommended, "买不起时「不买」应被推荐")
    }

    /// 买得起的判断要与"买后最低现金是否仍在缓冲之上"一致（不能自相矛盾）。
    func testFeasibilityMatchesCashPath() {
        let rich = decide("能不能买 ¥3,000 的电脑", balance: 50_000_00)
        let buy = try? XCTUnwrap(rich.options.first { !$0.isNoAction })
        XCTAssertNotNil(buy)
        XCTAssertEqual(buy!.verdict, .feasible, "现金充裕时应可行：\(rich.headline)")
        if let after = buy!.minimumCashAfterMinor {
            XCTAssertGreaterThanOrEqual(after, 0)
        }

        let poor = decide("能不能买 ¥100,000 的车", balance: 1_500_00)
        let infeasible = try? XCTUnwrap(poor.options.first { !$0.isNoAction })
        XCTAssertEqual(infeasible!.verdict, .infeasible, "明显超出能力时不可行：\(poor.headline)")
        XCTAssertTrue(poor.headline.contains("不建议") || poor.headline.contains("缺口"), poor.headline)
    }

    /// 给结论就必须说清"什么情况下结论会变"（可证伪），以及必须带免责说明。
    func testDecisionIsFalsifiableAndDisclaimed() {
        let answer = decide("能不能买 ¥100,000 的车", balance: 1_500_00)
        XCTAssertFalse(answer.whatWouldChange.isEmpty, "必须说明什么情况下结论会变")
        XCTAssertTrue(answer.caveats.contains { $0.contains("不构成") }, "必须说明不构成消费建议：\(answer.caveats)")
        XCTAssertFalse(answer.calculations.isEmpty, "必须给出计算口径（INV-16）")
    }

    /// 数据太少时结论要保守（不能拿几天数据就下"买得起"的断言）。
    func testSparseDataYieldsConservativeConclusion() {
        let answer = decide("能不能买 ¥3,000 的电脑", balance: 50_000_00, observedDays: 3)
        XCTAssertTrue(answer.sufficiency == .d1Minimal || answer.sufficiency == .d2Limited || answer.sufficiency == .d0None,
                      "只有 3 天数据时充分性应偏低，实际 \(answer.sufficiency)")
        XCTAssertFalse(answer.caveats.isEmpty, "数据不足必须写进注意事项")
    }

    /// 没识别到金额时：只给 No-Action，并告诉用户该怎么说（而不是猜一个金额）。
    func testDecisionWithoutAmountAsksForIt() {
        let answer = decide("能不能买电脑")
        XCTAssertEqual(answer.options.count, 1)
        XCTAssertTrue(answer.options[0].isNoAction)
        XCTAssertTrue(answer.headline.contains("¥3,000") || answer.headline.contains("这样说"),
                      "应示范怎么问：\(answer.headline)")
    }

    /// 决策类问题不能被误判成普通记账问题（否则会在记账流程里被当金额解析）。
    func testDecisionQuestionRouting() {
        XCTAssertTrue(DecisionEngine.isDecisionQuestion("能不能买 ¥3,000 的电脑"))
        XCTAssertTrue(DecisionEngine.isDecisionQuestion("该不该买这个包"))
        XCTAssertFalse(DecisionEngine.isDecisionQuestion("午饭 25"), "普通记账不该进决策流程")
        XCTAssertFalse(DecisionEngine.isDecisionQuestion("这个月花了多少"))
    }

    // MARK: - 金额呈现（用户对钱的样子最敏感）

    /// 整数金额不显示多余小数（¥4,823 而不是 ¥4,823.00）。
    func testWholeAmountsHaveNoFalseCents() {
        XCTAssertEqual(YZMoney.format(minor: 482_300), "¥4,823")
        XCTAssertEqual(YZMoney.format(minor: 0), "¥0")
        XCTAssertEqual(YZMoney.format(minor: 100), "¥1")
    }

    /// 有零头时才显示两位小数。
    func testFractionalAmountsKeepCents() {
        XCTAssertEqual(YZMoney.format(minor: 482_345), "¥4,823.45")
        XCTAssertEqual(YZMoney.format(minor: 5), "¥0.05")
    }

    /// 估算值按百元取整，**不能**看起来精确到分。
    func testApproximateRoundsCoarsely() {
        XCTAssertEqual(YZMoney.format(minor: 482_345, approximate: true), "¥4,800")
        XCTAssertEqual(YZMoney.format(minor: 478_900, approximate: true), "¥4,800")
    }

    /// 负数要写成 `-¥15` 而不是 `¥-15`——¥ 应在符号之后（中文与会计惯例都如此）。
    func testNegativeAmountsPutSignBeforeCurrencySymbol() {
        let formatted = YZMoney.format(minor: -1_500)
        XCTAssertEqual(formatted, "-¥15", "实际：\(formatted)")
        XCTAssertFalse(formatted.contains("¥-"), "不该出现 ¥- 这种写法")
        // 近似值是**按百元取整**的（刻意粗，避免让估计值看起来精确）：
        // ¥150 → ¥200，¥140 → ¥100。
        XCTAssertEqual(YZMoney.format(minor: -15_000, approximate: true), "-¥200")
        XCTAssertEqual(YZMoney.format(minor: 14_000, approximate: true), "¥100")
    }

    /// 图表坐标轴的紧凑格式：≥1 万按「万」，负数也要正常。
    func testCompactAxisLabels() {
        XCTAssertEqual(YZMoney.compactYuan(500), "500")
        XCTAssertEqual(YZMoney.compactYuan(9_999), "9999")
        XCTAssertEqual(YZMoney.compactYuan(12_000), "1.2万")
        XCTAssertEqual(YZMoney.compactYuan(20_000), "2万")
        XCTAssertEqual(YZMoney.compactYuan(-30), "-30")
    }

    // MARK: - 信任层（INV-16：数字可追溯）

    /// 决策类回答也要能落到账本事实（不只是 Ask 的回答）。
    func testDecisionGroundingReachesLedger() {
        let answer = decide("能不能买 ¥3,000 的电脑", balance: 50_000_00)
        // 用 safeToSpend（账本相关）而不是 .unknown：
        // 决策的"可用余量"是由账本推出来的，证据链理应收进账本事实；
        // 而 .unknown 现在明确表示"与账本无关的纯计算/答不上来"（例如贷款计算），不带交易节点。
        let financial = FinancialAnswer(
            intent: .safeToSpend,
            headline: answer.headline,
            keyMetrics: [AskMetric(label: "可用余量", valueMinor: 4_000_00, currency: cny)],
            evidence: answer.options.compactMap { $0.impact },
            calculations: answer.calculations,
            caveats: answer.caveats
        )
        let grounded = AnswerGrounding.ground(
            financial, ledgerVersion: 3,
            // 证据链要能回到账本事实，就必须把真实交易给它（传空数组当然追不到）
            transactions: (1...30).map { tx(20_000, daysAgo: $0) },
            reference: reference
        )
        XCTAssertFalse(grounded.chain.nodes.isEmpty)
        XCTAssertTrue(grounded.chain.reachesLedgerFact, "决策数字也要能追到账本")
    }
}
