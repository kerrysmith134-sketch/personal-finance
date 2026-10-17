import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **身份标签**（用户需求 + 他的纠结）。
///
/// 用户原话：*"要不要加一个身份标签，比如这笔钱是给我儿子花的，就生成一个他的标签，
/// 这笔是我自己的就是默认，这笔是我女儿的等等。但是，有些钱，比如超市购物是没办法
/// 分清楚的是共享的，所以我对加标签有点纠结。"*
///
/// 设计结论（已确认）：标签是**加性**的，不是**划分**的。本文件把三条结论变成可执行的断言：
///   1. 不打标签**不影响任何总额**（未归属是正常状态，不是缺失）；
///   2. **「未归属」必须作为常驻一行**存在；
///   3. **绝不允许把"各人合计"当成"总支出"**——两者不等是正常的。
final class BeneficiaryTagTests: XCTestCase {
    private var store: LedgerStore!
    private let reference = Date()

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(
        _ amountMinor: Int64, type: TransactionType = .expense, tag: BeneficiaryTagID? = nil
    ) async throws -> Transaction {
        let transaction = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: type,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: reference, source: .manual
        ))
        if let tag {
            try await store.setBeneficiary(transactionID: transaction.id, tagID: tag)
            return try await store.fetchTransaction(transaction.id) ?? transaction
        }
        return transaction
    }

    // MARK: 加性模型

    /// **核心**：总支出 = 各人合计 + 未归属。共享支出（超市）自然落在未归属里。
    func testSummaryIsAdditiveAndKeepsUnattributed() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        _ = try await store.ensureBeneficiaryTag(named: "我")

        _ = try await record(120_000, tag: son.id)          // 给儿子报班 1200
        _ = try await record(300_000, tag: nil)             // 超市 3000（共享，说不清是谁的）
        _ = try await record(50_000, tag: nil)              // 水电 500（共享）

        let transactions = try await store.fetchTransactions()
        let tags = try await store.fetchBeneficiaryTags()
        let summary = BeneficiaryEngine.summary(transactions: transactions, tags: tags, currency: .cny)

        XCTAssertEqual(summary.perTag.first?.amountMinor, 120_000)
        XCTAssertEqual(summary.unattributedMinor, 350_000, "共享支出落在未归属，不是被硬分给某个人")
        XCTAssertEqual(summary.unattributedCount, 2)

        // 总支出
        let total = transactions
            .filter { $0.countsTowardTotals && $0.type == .expense }
            .reduce(0) { $0 + $1.amount.minorUnits }
        XCTAssertEqual(total, 470_000)
        // **完整性**：各人 + 未归属 == 总支出
        XCTAssertTrue(BeneficiaryRule.isComplete(summary: summary, totalSpendingMinor: total))
        // 而"各人合计" **不等于** 总支出 —— 这是**正常且必须如实展示**的
        XCTAssertNotEqual(summary.attributedMinor, total)
    }

    /// 没打任何标签时，「未归属」就等于总支出、各人合计为 0 —— 这是完全正常的起点。
    ///
    /// 这条防的是"把没标签当成错误"的诱惑（弹提示、逼用户补标签）。
    func testNoTagsAtAllIsAPerfectlyValidState() async throws {
        _ = try await record(199_000)
        let transactions = try await store.fetchTransactions()
        let summary = BeneficiaryEngine.summary(
            transactions: transactions, tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertTrue(summary.perTag.isEmpty)
        XCTAssertEqual(summary.unattributedMinor, 199_000)
        XCTAssertEqual(summary.attributedMinor, 0)
        XCTAssertTrue(BeneficiaryRule.isComplete(summary: summary, totalSpendingMinor: 199_000))
    }

    /// 只统计**支出**：收入没有"为谁花的"概念。
    func testIncomeIsNotAttributed() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        _ = try await record(500_000, type: .income, tag: son.id)
        _ = try await record(100_000, tag: son.id)

        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertEqual(summary.perTag.first?.amountMinor, 100_000, "收入不该算进「为谁花的」")
    }

    // MARK: 标签管理

    func testEnsureTagIsIdempotentByName() async throws {
        let first = try await store.ensureBeneficiaryTag(named: "儿子")
        let second = try await store.ensureBeneficiaryTag(named: "儿子")
        XCTAssertEqual(first.id, second.id, "同名不该建出两个标签")
        let all = try await store.fetchBeneficiaryTags()
        XCTAssertEqual(all.count, 1)
    }

    func testClearingTagReturnsTransactionToUnattributed() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(88_000, tag: son.id)
        try await store.setBeneficiary(transactionID: transaction.id, tagID: nil)

        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertTrue(summary.perTag.isEmpty)
        XCTAssertEqual(summary.unattributedMinor, 88_000, "取消归属后回到未归属")
    }

    // MARK: 从话里认（不让用户"选"）

    func testMatcherFindsExistingTag() {
        let son = BeneficiaryTag(name: "儿子")
        let daughter = BeneficiaryTag(name: "女儿")
        let tags = [son, daughter]

        XCTAssertEqual(BeneficiaryMatcher.match(text: "给儿子买书 68", tags: tags).tag?.name, "儿子")
        XCTAssertEqual(BeneficiaryMatcher.match(text: "给女儿报钢琴班 2000", tags: tags).tag?.name, "女儿")
        XCTAssertNil(BeneficiaryMatcher.match(text: "买咖啡 35", tags: tags).tag, "没提人就不该硬套")
    }

    /// 标签还没建时，抽出候选名交给调用方决定要不要建（"给儿子买书"→ 建「儿子」）。
    func testMatcherProposesNameWhenTagDoesNotExistYet() {
        let match = BeneficiaryMatcher.match(text: "给儿子买书 68", tags: [])
        XCTAssertNil(match.tag)
        XCTAssertEqual(match.candidateName, "儿子")
    }

    /// 「给我自己」里的"我"不是标签名——别建出一个叫「我」的标签。
    func testMatcherIgnoresPronouns() {
        XCTAssertNil(BeneficiaryMatcher.match(text: "给我自己买杯咖啡 35", tags: []).candidateName)
    }

    /// 长名优先：有「大儿子」时不该被「儿子」抢走。
    func testLongerTagNameWins() {
        let tags = [BeneficiaryTag(name: "儿子"), BeneficiaryTag(name: "大儿子")]
        XCTAssertEqual(BeneficiaryMatcher.match(text: "给大儿子交学费 5000", tags: tags).tag?.name, "大儿子")
    }
}

// MARK: - TDD 轮次 6–10：标签生命周期

/// 标签是可以被用户**管理**的东西（改名、删掉、按用量排序）。
/// 这些操作都碰账本引用，所以每一条都要有明确语义，不能"看起来删了其实还在"。
final class BeneficiaryTagLifecycleTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(_ amountMinor: Int64, tag: BeneficiaryTagID?) async throws -> Transaction {
        let transaction = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: Date(), source: .manual
        ))
        if let tag {
            try await store.setBeneficiary(transactionID: transaction.id, tagID: tag)
        }
        return transaction
    }

    // 轮次 6 · 名字规范化

    /// 首尾空白不该造出两个"看起来一样"的标签（用户手输很容易带空格）。
    func testTagNamesAreTrimmedSoWhitespaceDoesNotDuplicate() async throws {
        let first = try await store.ensureBeneficiaryTag(named: "儿子")
        let second = try await store.ensureBeneficiaryTag(named: "  儿子  ")
        XCTAssertEqual(first.id, second.id, "带空格的同名不该另建一个")
        let all = try await store.fetchBeneficiaryTags()
        XCTAssertEqual(all.count, 1)
    }

    /// 空名/纯空白必须被拒绝：它会在界面上显示成一个空白行，用户无法理解也无法选择。
    func testEmptyTagNameIsRejected() async throws {
        for bad in ["", "   ", "\n"] {
            do {
                _ = try await store.ensureBeneficiaryTag(named: bad)
                XCTFail("空名应当被拒绝：\(bad.debugDescription)")
            } catch {
                // 期望抛错
            }
        }
    }

    // 轮次 7 · 改名

    /// 改名后**历史账目必须跟着新名字**（同一个 ID，引用不变）。
    func testRenamingTagKeepsExistingTransactions() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let transaction = try await record(50_000, tag: son.id)

        try await store.renameBeneficiaryTag(id: son.id, to: "大宝")

        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertEqual(tags.first?.name, "大宝")
        let refreshed = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(refreshed?.beneficiaryTagID, son.id, "改名不该动账目的引用")
        // 报表用新名字
        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(), tags: tags, currency: .cny
        )
        XCTAssertEqual(summary.perTag.first?.tag.name, "大宝")
        XCTAssertEqual(summary.perTag.first?.amountMinor, 50_000)
    }

    /// 改成已存在的名字要**拒绝**（否则两个标签同名，报表会出现两行一样的名字）。
    func testRenamingToExistingNameIsRejected() async throws {
        _ = try await store.ensureBeneficiaryTag(named: "儿子")
        let daughter = try await store.ensureBeneficiaryTag(named: "女儿")
        do {
            try await store.renameBeneficiaryTag(id: daughter.id, to: "儿子")
            XCTFail("改成已存在的名字应当被拒绝")
        } catch {
            // 期望抛错
        }
    }

    // 轮次 8 · 删除

    /// 删除标签：账目**不能丢**，只是回到「未归属」。
    ///
    /// 这是"删标签"与"删账目"的分界线：标签只是归属，删它不该让任何一笔支出消失。
    func testDeletingTagReturnsTransactionsToUnattributed() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        _ = try await record(50_000, tag: son.id)
        _ = try await record(30_000, tag: nil)

        try await store.deleteBeneficiaryTag(id: son.id)

        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertTrue(tags.isEmpty, "标签应当被删掉")
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.filter { $0.type == .expense }.count, 2, "账目一笔都不能少")
        // 那笔 500 回到未归属
        let summary = BeneficiaryEngine.summary(transactions: transactions, tags: tags, currency: .cny)
        XCTAssertEqual(summary.unattributedMinor, 80_000, "原来是未归属的 300 + 回来的 500")
        XCTAssertTrue(summary.perTag.isEmpty)
    }

    /// 删除不存在的标签不该崩，也不该悄悄成功（返回是否真的删掉了）。
    func testDeletingUnknownTagReportsItDidNothing() async throws {
        let removed = try await store.deleteBeneficiaryTag(id: BeneficiaryTagID())
        XCTAssertFalse(removed, "不存在的标签应当报告'没删到'")
    }

    // 轮次 9 · 用量排序

    /// 标签应当能按**用量**排序——常用的排前面，选择器才顺手。
    func testTagsCanBeOrderedByUsage() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let me = try await store.ensureBeneficiaryTag(named: "我")
        _ = try await store.ensureBeneficiaryTag(named: "女儿")   // 一次没用过
        _ = try await record(10_000, tag: son.id)
        _ = try await record(20_000, tag: son.id)
        _ = try await record(30_000, tag: me.id)

        let ordered = try await store.beneficiaryTagsByUsage()
        XCTAssertEqual(ordered.map(\.name), ["儿子", "我", "女儿"], "按次数降序，没用过的排最后")
    }

    // 轮次 10 · 手动指定归属

    /// 用户手动把一笔改到另一个标签（"这笔其实是给女儿的"）。
    func testReassigningTransactionMovesItBetweenTags() async throws {
        let son = try await store.ensureBeneficiaryTag(named: "儿子")
        let daughter = try await store.ensureBeneficiaryTag(named: "女儿")
        let transaction = try await record(50_000, tag: son.id)

        try await store.setBeneficiary(transactionID: transaction.id, tagID: daughter.id)

        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(), currency: .cny
        )
        XCTAssertEqual(summary.perTag.count, 1, "同一笔只该出现在一个标签下")
        XCTAssertEqual(summary.perTag.first?.tag.name, "女儿")
        XCTAssertEqual(summary.perTag.first?.amountMinor, 50_000)
        XCTAssertEqual(summary.unattributedMinor, 0)
    }
}
