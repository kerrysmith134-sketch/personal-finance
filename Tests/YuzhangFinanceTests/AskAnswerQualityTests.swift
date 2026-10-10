import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// Ask 的**回答质量**：不只是"能答"，而是"答得对、答得自洽、答得可追溯"。
///
/// 三条判据（对应项目的红线与产品承诺）：
///   1. 数字必须与账本一致（不能自己算出个别的数）；
///   2. 同一个回答内部不能自相矛盾（headline 与 metrics 必须对得上）；
///   3. 数字必须**可追溯**（INV-16：任何 AI 给出的数字都要能指出来源与口径）。
///
/// 另外要验证"归因正确"：问为什么花多了，必须点名真正的贡献分类，而不是泛泛说"波动"。
final class AskAnswerQualityTests: XCTestCase {
    private var calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai") ?? .gmt
        return calendar
    }()
    private let cny = CurrencyCode.cny
    /// 参考日：10 月 20 日（本月已过 2/3，基线是 7–9 月）
    private lazy var reference: Date = calendar.date(from: DateComponents(
        year: 2026, month: 10, day: 20, hour: 15
    ))!

    private let dining = CategoryID()
    private let transport = CategoryID()
    private var categories: [CategoryRecord] {
        [CategoryRecord(id: dining, name: "餐饮", isDefault: false, kind: .expense),
         CategoryRecord(id: transport, name: "交通", isDefault: false, kind: .expense)]
    }

    private func tx(_ type: TransactionType, _ minor: Int64, _ year: Int, _ month: Int, _ day: Int,
                    category: CategoryID? = nil) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: calendar.date(from: DateComponents(year: year, month: month, day: day, hour: 12))!,
            categoryID: category, source: .manual
        )
    }

    /// 过去三个月：餐饮 3 万/月、交通 1 万/月（基线）。
    /// 本月（截至 20 日）：餐饮 3.5 万、交通 1 万，另有收入 15 万。
    private func dataset() -> [Transaction] {
        var transactions: [Transaction] = []
        for month in [7, 8, 9] {
            transactions.append(tx(.expense, 30_000_00, 2026, month, 10, category: dining))
            transactions.append(tx(.expense, 10_000_00, 2026, month, 12, category: transport))
            transactions.append(tx(.income, 150_000_00, 2026, month, 5))
        }
        transactions.append(tx(.expense, 20_000_00, 2026, 10, 5, category: dining))
        transactions.append(tx(.expense, 15_000_00, 2026, 10, 8, category: dining))   // 餐饮合计 5 万
        transactions.append(tx(.expense, 10_000_00, 2026, 10, 9, category: transport))
        transactions.append(tx(.income, 150_000_00, 2026, 10, 5))
        return transactions
    }

    private func ask(_ question: String, safeToSpend: Int64? = 3_000_00) -> FinancialAnswer {
        AskEngine.answer(
            question,
            context: AskContext(
                transactions: dataset(), categories: categories,
                currency: cny, timeZone: calendar.timeZone, safeToSpendMinor: safeToSpend
            ),
            reference: reference, calendar: calendar
        )
    }

    private func metric(_ answer: FinancialAnswer, _ label: String) -> Int64? {
        answer.keyMetrics.first { $0.label.contains(label) }?.valueMinor
    }

    // MARK: - 数字正确

    func testSpendingAnswerMatchesLedger() {
        let answer = ask("这个月花了多少")
        // 本月：餐饮 2+1.5=3.5 万 + 交通 1 万 = 4.5 万
        XCTAssertEqual(metric(answer, "支出"), 45_000_00, "本月支出应为餐饮 3.5 万 + 交通 1 万")
    }

    func testIncomeAnswerMatchesLedger() {
        let answer = ask("这个月收入多少")
        XCTAssertEqual(metric(answer, "收入"), 150_000_00)
    }

    func testNetFlowAnswerIsIncomeMinusExpense() {
        let answer = ask("这个月结余多少")
        XCTAssertEqual(metric(answer, "结余"), 105_000_00, "收入 15 万 − 支出 4.5 万")
    }

    /// 「还能花多少」必须**原样复述**首页卡片那个数（不在 Ask 里另算）。
    func testSafeToSpendAnswerRepeatsTheCardNumber() {
        let answer = ask("我还能花多少", safeToSpend: 8_888_00)
        XCTAssertEqual(metric(answer, "放心花"), 8_888_00, "必须与首页卡片一致")
    }

    /// 拿不到那个数时如实说拿不到，绝不临时拍一个（禁假精确）。
    func testSafeToSpendWithoutNumberIsHonest() {
        let answer = ask("我还能花多少", safeToSpend: nil)
        XCTAssertTrue(answer.keyMetrics.isEmpty, "没有数字就不该给数字")
        XCTAssertTrue(answer.headline.contains("估算") || answer.headline.contains("数据"),
                      "应说明原因：\(answer.headline)")
    }

    // MARK: - 归因正确

    /// 问"为什么花这么多"必须点名真正的贡献分类（餐饮），而不是泛泛说"正常波动"。
    func testWhySpendingMoreNamesTheRealContributor() {
        let answer = ask("这个月为什么花这么多")
        XCTAssertTrue(answer.headline.contains("餐饮"), "应点名餐饮（它才是增量来源）：\(answer.headline)")
        XCTAssertFalse(answer.headline.contains("数据还不够"), "数据充足时不该说数据不够：\(answer.headline)")
        XCTAssertTrue(answer.headline.contains("高"), "本月日均明显高于基线，应说「高」：\(answer.headline)")
    }

    /// 没有基线数据时要**诚实说不够**，而不是编一个对比出来。
    func testWhySpendingWithoutBaselineIsHonest() {
        let answer = AskEngine.answer(
            "为什么这个月花这么多",
            context: AskContext(
                transactions: [tx(.expense, 5_000_00, 2026, 10, 5, category: dining)],
                categories: categories, currency: cny, timeZone: calendar.timeZone
            ),
            reference: reference, calendar: calendar
        )
        XCTAssertTrue(answer.headline.contains("数据还不够") || answer.headline.contains("无法"),
                      "缺基线时应明说，实际：\(answer.headline)")
    }

    // MARK: - 自洽与可追溯（红线）

    /// 同一回答内部不能自相矛盾：headline 里出现的金额要与 metrics 对得上。
    func testAnswerIsInternallyConsistent() {
        var failures: [String] = []
        // 只检查"给出单一结论数字"的问法。「为什么花这么多」的主结论是**百分比与归因**，
        // 它的 metric 是当月支出总额（正文不必复述这个数）——对它硬套这条会误报。
        for question in ["这个月花了多少", "这个月收入多少", "这个月结余多少", "我还能花多少"] {
            let answer = ask(question)
            guard let first = answer.keyMetrics.first else { continue }
            let yuan = Double(first.valueMinor) / 100
            // headline 中应出现该数值（允许"约"与千分位）
            let formatted = String(format: "%.0f", yuan)
            let grouped = NumberFormatter.localizedString(from: NSNumber(value: yuan), number: .decimal)
            if !answer.headline.contains(formatted) && !answer.headline.contains(grouped) {
                failures.append("「\(question)」headline 与 metrics 对不上：headline=\(answer.headline) metric=\(yuan)")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// INV-16：给出数字的回答必须能说出**口径与来源**（calculations 不能为空）。
    func testNumericAnswersAreTraceable() {
        var failures: [String] = []
        for question in ["这个月花了多少", "这个月收入多少", "这个月结余多少", "我还能花多少", "为什么这个月花这么多"] {
            let answer = ask(question)
            guard !answer.keyMetrics.isEmpty else { continue }
            if answer.calculations.isEmpty {
                failures.append("「\(question)」给了数字却没给计算口径（违反 INV-16）")
            }
        }
        XCTAssertTrue(failures.isEmpty, failures.joined(separator: "\n"))
    }

    /// 落到 GroundedAnswer 时，数字类结论的证据链必须能回到账本事实。
    func testGroundingReachesLedgerFacts() {
        let answer = ask("这个月花了多少")
        let grounded = AnswerGrounding.ground(
            answer, ledgerVersion: 7, transactions: dataset(), reference: reference
        )
        XCTAssertFalse(grounded.chain.nodes.isEmpty, "证据链不能为空")
        XCTAssertTrue(grounded.chain.reachesLedgerFact, "数字必须能追到账本事实：\(grounded.chain.nodes.map(\.truthType.rawValue))")
        XCTAssertGreaterThan(grounded.coverage, 0)
    }

    /// 回答不了的问题要**明确说不知道**，不能硬凑一个数字。
    func testUnknownQuestionDoesNotInventNumbers() {
        let answer = ask("今天天气怎么样")
        XCTAssertEqual(answer.intent, .unknown)
        XCTAssertTrue(answer.keyMetrics.isEmpty, "不相关的问题不该返回财务数字")
    }

    /// 所有回答都要给一句"这意味着什么/我该怎么办"，不能只丢数字。
    func testEveryAnswerHasAReadableHeadline() {
        for question in ["这个月花了多少", "这个月收入多少", "这个月结余多少", "我还能花多少",
                         "为什么这个月花这么多", "今天天气怎么样"] {
            let answer = ask(question)
            XCTAssertFalse(answer.headline.isEmpty, "「\(question)」没有回答正文")
            XCTAssertLessThan(answer.headline.count, 400, "「\(question)」的回答过于冗长，用户读不完")
        }
    }
}
