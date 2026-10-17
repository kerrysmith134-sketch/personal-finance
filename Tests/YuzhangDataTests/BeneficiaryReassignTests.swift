import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **改归属**（TDD 轮次 31–36）：已记账之后改口"这笔其实是给女儿的"。
///
/// 用户会这么用，是因为记账当下他未必想到要说"给谁"。
/// 所以这一层的关键性质是：**归属随时可改，而且改完报表立刻对**。
final class BeneficiaryReassignTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(_ amountMinor: Int64, type: TransactionType = .expense) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: type,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: Date(), source: .manual
        ))
    }

    private func summary() async throws -> BeneficiarySummary {
        BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
    }

    // 轮次 31 · 未归属 → 某个标签

    /// 记账时没归属，事后补上：那笔要从未归属**移走**，不许两边都算。
    func testAssigningAfterTheFactMovesItOutOfUnattributed() async throws {
        let transaction = try await record(50_000)
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        try await store.setBeneficiary(transactionID: transaction.id, tagID: son.id)

        let summary = try await summary()
        XCTAssertEqual(summary.perTag.first?.tag.name, "儿子")
        XCTAssertEqual(summary.perTag.first?.amountMinor, 50_000)
        XCTAssertEqual(summary.unattributedMinor, 0, "左边算了，未归属就必须是 0（不能两边都算）")
    }

    // 轮次 32 · 标签 → 另一个标签

    /// 从"儿子"改到"女儿"：钱只能出现在一个标签下。
    func testReassigningBetweenTagsLeavesNoDuplicate() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let daughter = try await store.ensureBeneficiaryTag(named: "女儿")
        let transaction = try await record(50_000)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: son.id)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: daughter.id)

        let summary = try await summary()
        XCTAssertEqual(summary.perTag.count, 1, "同一笔只能出现在一个标签下")
        XCTAssertEqual(summary.perTag.first?.tag.name, "女儿")
        XCTAssertEqual(summary.attributedMinor + summary.unattributedMinor, 50_000, "总额不能被重复计算")
    }

    // 轮次 33 · 取消归属

    /// 取消归属 → 回到未归属（不是消失、不是归到 0）。
    func testClearingAssignmentReturnsMoneyToUnattributed() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(50_000)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: son.id)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: nil)

        let summary = try await summary()
        XCTAssertTrue(summary.perTag.isEmpty, "不该还挂在儿子名下")
        XCTAssertEqual(summary.unattributedMinor, 50_000, "钱要回到未归属，一分不少")
    }

    // 轮次 34 · 改归属不动金额

    /// **归属只是属性**：改它不许碰金额、类型、报销状态。
    func testReassigningTouchesNothingButAttribution() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(50_000)
        let before = try await store.fetchTransaction(transaction.id)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: son.id)
        let after = try await store.fetchTransaction(transaction.id)

        XCTAssertEqual(before?.amount.minorUnits, after?.amount.minorUnits)
        XCTAssertEqual(before?.type, after?.type)
        XCTAssertEqual(before?.reimbursement, after?.reimbursement)
        XCTAssertEqual(before?.accountID, after?.accountID)
        XCTAssertEqual(before?.occurredAt, after?.occurredAt)
    }

    // 轮次 35 · 给不存在的标签（**必须被拒绝**）

    /// 指定一个不存在的标签：数据库外键会**直接拒绝**。
    ///
    /// 这条比我原先的期望更好——我本来以为存储层会放过、要靠报表兜住。
    /// 实测 SQLite 的 `REFERENCES beneficiary_tags(id)` 就把它挡住了，
    /// 于是根本不会出现"指向不存在标签"的悬空引用（那类脏数据会让报表永远对不平）。
    /// 所以这里断言的是**拒绝**，并且账目保持原样（不能出现"改了一半"）。
    func testAssigningToUnknownTagIsRejectedByForeignKey() async throws {
        let transaction = try await record(50_000)
        let ghost = BeneficiaryTagID()
        do {
            try await store.setBeneficiary(transactionID: transaction.id, tagID: ghost)
            XCTFail("指向不存在的标签应当被拒绝")
        } catch {
            // 期望抛错（FOREIGN KEY constraint failed）
        }
        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertNil(refreshed?.beneficiaryTagID, "被拒绝后账目必须保持原样")
    }

    /// **竞态**：UI 打开"改归属"时那个标签还在，保存时已被别的页面删掉。
    ///
    /// 这是真实会发生的（两个入口都能删标签），所以行为必须明确：
    /// 拒绝、账目保持原样、由调用方提示用户"标签已经不在了"——而不是静默失败。
    func testAssigningToATagDeletedMeanwhileFailsCleanly() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(50_000)
        try await store.deleteBeneficiaryTag(id: son.id)

        do {
            try await store.setBeneficiary(transactionID: transaction.id, tagID: son.id)
            XCTFail("标签已被删除，应当拒绝")
        } catch {
            // 期望抛错
        }
        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertNil(refreshed?.beneficiaryTagID)
        let summary = try await summary()
        XCTAssertEqual(summary.unattributedMinor, 50_000, "钱必须还在（回到未归属），不能丢")
    }

    // 轮次 36 · 收入也能标归属但不进报表

    /// 用户可能给一笔收入也标上归属（红包是给儿子的）。存储层允许，但报表**只算支出**——
    /// 这样"为谁花的"这个数不会被收入污染。
    func testIncomeAssignmentIsStoredButExcludedFromReport() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let income = try await record(200_000, type: .income)
        try await store.setBeneficiary(transactionID: income.id, tagID: son.id)
        _ = try await record(50_000)   // 一笔未归属支出，让报表非空

        let summary = try await summary()
        XCTAssertNil(summary.perTag.first { $0.tag.name == "儿子" }, "收入不该让「儿子」出现在报表里")
        XCTAssertEqual(summary.unattributedMinor, 50_000)
    }
}

/// **按 ID 精确落归属**（TDD 轮次 37–40）。
///
/// 为什么单独盯这件事：确认卡上用户"已经选定了"，这一步**不能退化成再猜一次**。
/// 按名字重查在改名之后会指向错误的人，甚至会凭空建出一个同名新标签。
final class BeneficiaryAssignmentByIdentityTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(_ amountMinor: Int64) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: Date(), source: .manual
        ))
    }

    // 轮次 37 · 改了名之后，按 ID 落仍然落到同一个人

    /// 用户在卡上选了「大宝」；保存前那个标签被改名成「小明」。
    /// 按 ID 落 → 仍然是同一个标签（不会因为名字变了而失败或新建）。
    func testAssigningByIdSurvivesARename() async throws {
        let tag = try await store.ensureBeneficiaryTag(named: "大宝")
        let transaction = try await record(50_000)
        try await store.renameBeneficiaryTag(id: tag.id, to: "小明")

        try await store.setBeneficiary(transactionID: transaction.id, tagID: tag.id)

        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertEqual(tags.count, 1, "不该因为改名而多出一个标签")
        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(refreshed?.beneficiaryTagID, tag.id, "必须仍然是同一个标签")
    }

    // 轮次 38 · 同名竞争下按 ID 不歧义

    /// 两个标签名字不同但用户选的是其中一个 —— 按 ID 落不会串。
    func testAssigningByIdIsUnambiguousWhenNamesOverlap() async throws {
        let elder = try await store.ensureBeneficiaryTag(named: "儿子")
        let younger = try await store.ensureBeneficiaryTag(named: "小儿子")
        let transaction = try await record(50_000)

        try await store.setBeneficiary(transactionID: transaction.id, tagID: younger.id)

        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(refreshed?.beneficiaryTagID, younger.id)
        XCTAssertNotEqual(refreshed?.beneficiaryTagID, elder.id, "不能串到名字相近的那个")
    }

    // 轮次 39 · 删除后按 ID 落失败但记账不受影响

    /// 归属失败**不能影响记账**：归属是属性，记账是事实。
    /// 落在存储层就是"抛错但不写" —— 交易必须完好无损。
    func testFailedAssignmentLeavesTheTransactionIntact() async throws {
        let tag = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(50_000)
        try await store.deleteBeneficiaryTag(id: tag.id)

        try? await store.setBeneficiary(transactionID: transaction.id, tagID: tag.id)

        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(refreshed?.amount.minorUnits, 50_000, "金额必须完好")
        XCTAssertEqual(refreshed?.type, .expense)
        XCTAssertNil(refreshed?.beneficiaryTagID)
    }

    // 轮次 40 · 反复改归属不会累积脏数据

    /// 连续改 5 次：最终只落在最后一个标签下，总额不重复、不丢失。
    func testRepeatedReassignmentConvergesToTheLastChoice() async throws {
        let tags = try [
            await store.ensureBeneficiaryTag(named: "A"),
            await store.ensureBeneficiaryTag(named: "B"),
            await store.ensureBeneficiaryTag(named: "C"),
        ]
        let transaction = try await record(50_000)
        for tag in tags {
            try await store.setBeneficiary(transactionID: transaction.id, tagID: tag.id)
        }
        try await store.setBeneficiary(transactionID: transaction.id, tagID: nil)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: tags[1].id)

        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertEqual(summary.perTag.count, 1, "只该有最后选的那个标签")
        XCTAssertEqual(summary.perTag.first?.tag.name, "B")
        XCTAssertEqual(summary.perTag.first?.count, 1, "一笔就是一笔，不该被重复计")
        XCTAssertEqual(summary.attributedMinor + summary.unattributedMinor, 50_000)
    }
}
