import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **端到端**：说一句话 → 归属被认出来 → 报表能看见它。
///
/// 这一层才是用户真正体验到的部分：他只会说「给儿子买书 68」，
/// 既不关心 matcher 也不关心表结构。所以这里断言的是"说完之后账本与报表的样子"。
final class BeneficiaryPipelineTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let reference: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 8, hour: 12))!
    }()

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store, beneficiaries: store,
            clock: FixedClock(reference), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    private func confirm(_ text: String, skipAutoBeneficiary: Bool = false) async throws -> Transaction {
        let draft = try await pipeline.draft(from: text)
        return try await pipeline.confirm(
            draft, rawInput: text, source: .manual, skipAutoBeneficiary: skipAutoBeneficiary
        )
    }

    // 轮次 16 · 从话里建标签并落库

    /// **核心场景**：用户只说「给儿子买书 68」，标签应当被自动建出来并挂上这笔。
    func testConfirmingAttributedTextCreatesTagAndAssignsIt() async throws {
        let transaction = try await confirm("给儿子买书 68")

        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertEqual(tags.map(\.name), ["儿子"], "应当按用户说的词建出「儿子」标签")

        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(refreshed?.beneficiaryTagID, tags.first?.id, "这笔应当挂到「儿子」")

        // 报表看得见
        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(), tags: tags, currency: .cny
        )
        XCTAssertEqual(summary.perTag.first?.tag.name, "儿子")
        XCTAssertEqual(summary.perTag.first?.amountMinor, 6_800)
        XCTAssertEqual(summary.unattributedMinor, 0)
    }

    /// 第二次说同一个标签**不能**再建一个（复用）。
    func testSecondMentionReusesTheExistingTag() async throws {
        _ = try await confirm("给儿子买书 68")
        _ = try await confirm("给儿子买鞋 199")

        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertEqual(tags.count, 1, "同一个名字只该有一个标签")
        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(), tags: tags, currency: .cny
        )
        XCTAssertEqual(summary.perTag.first?.count, 2)
        XCTAssertEqual(summary.perTag.first?.amountMinor, 6_800 + 19_900)
    }

    // 轮次 17 · 用户去掉标签要真的生效

    /// 界面上点掉「给儿子」后，确认时**不该**再写归属——
    /// 否则"点掉了但库里还有"，比不给按钮更糟。
    func testSkippingAutoBeneficiaryLeavesItUnattributed() async throws {
        let transaction = try await confirm("给儿子买书 68", skipAutoBeneficiary: true)

        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertNil(refreshed?.beneficiaryTagID, "去掉后应当是未归属")
        let tagsAfterSkip = try await store.fetchBeneficiaryTags()
        XCTAssertTrue(tagsAfterSkip.isEmpty, "连标签也不该被建出来")

        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertEqual(summary.unattributedMinor, 6_800)
    }

    // 轮次 18 · 不误建标签

    /// 没提人就不该建标签（"买咖啡 35"）。
    func testEverydayExpenseDoesNotCreateATag() async throws {
        let transaction = try await confirm("买咖啡 35")
        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertNil(refreshed?.beneficiaryTagID)
        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertTrue(tags.isEmpty, "不该凭空建出标签：\(tags.map(\.name))")
    }

    /// 收入不参与归属（"给儿子"配在收入上是"我挣的"，没有"为谁花"的含义）。
    func testIncomeIsNotAttributed() async throws {
        let transaction = try await confirm("收到红包 200")
        XCTAssertEqual(transaction.type, .income)
        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertNil(refreshed?.beneficiaryTagID)
    }

    // 轮次 19 · 代词不建标签

    /// 「给我自己买杯咖啡」不该建出一个叫「我」或「我自己」的标签。
    func testPronounDoesNotBecomeATag() async throws {
        _ = try await confirm("给我自己买杯咖啡 35")
        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertTrue(tags.isEmpty, "代词不该变成标签：\(tags.map(\.name))")
    }

    // 轮次 20 · 归属与报销/拆分共存

    /// 归属是**独立的一条轴**：它不该干扰报销状态，也不该干扰金额。
    func testAttributionCoexistsWithReimbursement() async throws {
        let transaction = try await confirm("给儿子买书 68 要报销")
        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(refreshed?.reimbursement, .pending, "报销标记不受归属影响")
        XCTAssertNotNil(refreshed?.beneficiaryTagID, "归属不受报销标记影响")
        XCTAssertEqual(refreshed?.amount.minorUnits, 6_800, "金额一分不动")
    }
}
