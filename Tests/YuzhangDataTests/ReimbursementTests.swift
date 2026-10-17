import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **报销**（用户场景）：*"有时候买的一些东西是可报销的，比如我最近买了显示器，
/// 我也是要记下来的不然会忘，如果报销下来了就应该冲抵。"*
///
/// 这套测试要锁住三件事，其中第 1 条是**财务正确性**：
///   1. **报销冲抵支出，不是收入**（旧口径把报销记成收入 → 支出虚高 + 收入虚高）；
///   2. 买的时候能标"待报销"，让用户 **不忘**；
///   3. 报销到账时自动找到那笔垫款、冲抵、并留下可追溯的关系链。
final class ReimbursementTests: XCTestCase {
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
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(reference), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    private func confirm(_ text: String) async throws -> Transaction {
        let draft = try await pipeline.draft(from: text)
        return try await pipeline.confirm(draft, rawInput: text, source: .manual)
    }

    private func monthFlow() async throws -> CashflowSummary {
        let transactions = try await store.fetchTransactions()
        return CashflowEngine.cashflow(
            transactions: transactions,
            period: DateInterval(start: reference.addingTimeInterval(-30 * 86_400),
                                 end: reference.addingTimeInterval(30 * 86_400)),
            currency: .cny
        )
    }

    // MARK: 1. 财务正确性：报销是"减支出"，不是"加收入"

    /// 买 ¥2000 显示器 → 报销 ¥2000 到账。**净支出必须是 0**，且收入不被虚高。
    ///
    /// 这是本轮修掉的实质错误：旧口径把报销记成 income，会给出
    /// "支出 2000 + 收入 2000"—— 支出永远虚高、储蓄率永远虚高。
    func testReimbursementOffsetsExpenseInsteadOfInflatingIncome() async throws {
        _ = try await confirm("买显示器 2000 要报销")
        let before = try await monthFlow()
        XCTAssertEqual(before.expenseMinor, 200_000, "买的时候钱是真花出去了，支出先如实记着")
        XCTAssertEqual(before.incomeMinor, 0, "还没报销，不该有任何收入")

        _ = try await confirm("报销到账 2000")
        let after = try await monthFlow()
        XCTAssertEqual(after.expenseMinor, 0, "报销后净支出应为 0（冲抵）")
        XCTAssertEqual(after.incomeMinor, 0, "**报销不是收入**：不许出现在收入里")
    }

    /// 部分报销：花 2000、报 1200 → 净支出 800（差额确实是自己掏的）。
    func testPartialReimbursementLeavesTheGapAsRealSpending() async throws {
        _ = try await confirm("买显示器 2000 要报销")
        _ = try await confirm("报销到账 1200")
        let flow = try await monthFlow()
        XCTAssertEqual(flow.expenseMinor, 80_000, "只报了一部分，差额仍是自己的支出")
        XCTAssertEqual(flow.incomeMinor, 0)
    }

    // MARK: 2. "记下来不然会忘"：待报销清单

    func testReimbursableExpenseIsTrackedAsOutstanding() async throws {
        let monitor = try await confirm("买显示器 2000 要报销")
        XCTAssertEqual(monitor.reimbursement, .pending, "标了「要报销」就该进入待报销")

        let outstanding = try await store.fetchOutstandingReimbursements()
        XCTAssertEqual(outstanding.count, 1)
        XCTAssertEqual(outstanding.first?.id, monitor.id)

        let summary = ReimbursementEngine.summary(
            transactions: try await store.fetchTransactions(), currency: .cny
        )
        XCTAssertEqual(summary.outstandingMinor, 200_000)
        XCTAssertEqual(summary.outstandingCount, 1)
        XCTAssertTrue(summary.hasOutstanding, "有待报销时界面要能提示，否则用户会忘")
    }

    /// **反向保护**：普通消费不能被标成待报销（否则"待报销"清单会被垃圾淹没）。
    func testOrdinaryExpenseIsNotTreatedAsReimbursable() async throws {
        let coffee = try await confirm("咖啡 35")
        XCTAssertEqual(coffee.reimbursement, .notApplicable)
        let outstanding = try await store.fetchOutstandingReimbursements()
        XCTAssertTrue(outstanding.isEmpty)
    }

    // MARK: 3. 自动冲抵 + 可追溯

    func testArrivalAutomaticallyOffsetsAndLinksTheExpense() async throws {
        let monitor = try await confirm("买显示器 2000 要报销")
        let refund = try await confirm("报销到账 2000")

        // 那笔垫款被标成已报销
        let refreshed = try await store.fetchTransaction(monitor.id)
        XCTAssertEqual(refreshed?.reimbursement, .received, "冲抵后应标为已报销")
        let outstandingAfterOffset = try await store.fetchOutstandingReimbursements()
        XCTAssertTrue(outstandingAfterOffset.isEmpty, "不该还挂在待报销里")

        // 关系链可追溯："这笔钱是还哪笔的"
        let relations = try await store.fetchRelations(for: refund.id)
        XCTAssertEqual(relations.count, 1)
        XCTAssertEqual(relations.first?.type, TransactionRelationType.reimbursementLink)
        XCTAssertEqual(relations.first?.toTransactionID, monitor.id)
    }

    /// **报销到账没有对应垫款**时（例如报了别人替你花的钱），不硬连、也不报错。
    func testArrivalWithoutMatchingExpenseDoesNotInventALink() async throws {
        let refund = try await confirm("报销到账 500")
        let relations = try await store.fetchRelations(for: refund.id)
        XCTAssertTrue(relations.isEmpty, "没有可冲抵的支出就不该编一条关系")
        // 但钱回来的事实仍然算数：它冲减支出（可能把支出冲成 0，不会为负）
        let flow = try await monthFlow()
        XCTAssertEqual(flow.expenseMinor, 0)
    }

    /// 金额相等优先：有两笔待报销时，报销 2000 应冲那笔 2000 的，而不是更近的 800。
    func testExactAmountMatchWinsOverRecency() async throws {
        let monitor = try await confirm("买显示器 2000 要报销")
        _ = try await confirm("买键盘 800 要报销")
        _ = try await confirm("报销到账 2000")

        let refreshedMonitor = try await store.fetchTransaction(monitor.id)
        XCTAssertEqual(refreshedMonitor?.reimbursement, .received, "金额相等的那笔应当被优先冲抵")
        let stillOutstanding = try await store.fetchOutstandingReimbursements()
        XCTAssertEqual(stillOutstanding.count, 1, "键盘那笔还在等")
    }

    /// 报不下来 → `.writtenOff` 退出待报销，但**不补任何冲减**（它确实是你花的钱）。
    func testWrittenOffKeepsTheSpending() async throws {
        let monitor = try await confirm("买显示器 2000 要报销")
        try await store.setReimbursement(transactionID: monitor.id, status: .writtenOff)

        let afterWriteOff = try await store.fetchOutstandingReimbursements()
        XCTAssertTrue(afterWriteOff.isEmpty, "放弃了就不该再提醒")
        let flow = try await monthFlow()
        XCTAssertEqual(flow.expenseMinor, 200_000, "报不下来就是自己花的，支出不能被冲掉")
    }

    // MARK: 语境判读（"要报销" vs "报销到账"，方向相反）

    func testContextDistinguishesIntentFromArrival() {
        // 垫钱（未来语气）
        for text in ["买显示器 2000 要报销", "这个可以报销", "记得报销 300", "待报销 500"] {
            XCTAssertTrue(ReimbursementContext.isReimbursable(text), "\(text) 应判为「要报销」")
            XCTAssertFalse(ReimbursementContext.isArrival(text), "\(text) 不是到账")
        }
        // 钱回来（到账语气）
        for text in ["报销到账 2000", "差旅报销下来 1200", "报销打款 800", "收到报销 500"] {
            XCTAssertTrue(ReimbursementContext.isArrival(text), "\(text) 应判为「已到账」")
            XCTAssertFalse(ReimbursementContext.isReimbursable(text), "\(text) 不是「要报销」")
        }
    }

    /// 「买显示器 2000 要报销」里同时有"买"和"报销" —— 类型必须仍是**支出**。
    /// 这是个真陷阱：若只看"含报销"就判 refund，会变成一笔负支出。
    func testBuyingWithReimbursementIntentIsStillAnExpense() async throws {
        let monitor = try await confirm("买显示器 2000 要报销")
        XCTAssertEqual(monitor.type, .expense, "垫钱是支出，不能因为提到报销就变成退款")
        XCTAssertEqual(monitor.amount.minorUnits, 200_000)
    }

    /// 报销走 refund 类型，因此**不该**落进收入分类（「报销」曾是一个收入分类名）。
    func testReimbursementArrivalHasNoIncomeCategory() async throws {
        let refund = try await confirm("报销到账 2000")
        XCTAssertEqual(refund.type, .refund)
        XCTAssertNil(refund.categoryID, "报销不是收入，不该被归到收入分类口径下")
    }
}

// MARK: - 事后关联（用户原话场景）

/// 用户原话：*"我买显示器花了 1498，过一段时间我说'之前买显示器的 1498 报销下来了'，
/// 系统应该自动去完成相应的报销、冲抵。"*
///
/// 两个现实约束让"事后关联"比"当场标记"难：
///   · 用户**当初可能没标**"要报销"（事后才想起来说）→ 不能只搜 `.pending`；
///   · 用户换了个说法描述那笔（「显示器」vs「买显示器 1498」）→ 要看关键词。
final class ReimbursementMatchingTests: XCTestCase {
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
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(reference), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    private func confirm(_ text: String) async throws -> Transaction {
        let draft = try await pipeline.draft(from: text)
        return try await pipeline.confirm(draft, rawInput: text, source: .manual)
    }

    /// **核心场景**：当初**没标**要报销，事后一句话也要能自动冲抵。
    func testRetroactiveReimbursementLinksWithoutPriorMarking() async throws {
        let monitor = try await confirm("买显示器 1498")
        XCTAssertEqual(monitor.reimbursement, .notApplicable, "当初没说要报销")

        _ = try await confirm("之前买显示器的 1498 报销下来了")

        let refreshed = try await store.fetchTransaction(monitor.id)
        XCTAssertEqual(refreshed?.reimbursement, .received, "事后一句话也应自动完成冲抵")
        let flow = CashflowEngine.cashflow(
            transactions: try await store.fetchTransactions(),
            period: DateInterval(start: reference.addingTimeInterval(-30 * 86_400),
                                 end: reference.addingTimeInterval(30 * 86_400)),
            currency: .cny
        )
        XCTAssertEqual(flow.expenseMinor, 0, "净支出应为 0")
        XCTAssertEqual(flow.incomeMinor, 0, "且不算收入")
    }

    /// 金额对不上、但**东西说清了**：也应能认出来（用户经常记不准金额）。
    func testKeywordMatchWorksWhenAmountDiffers() async throws {
        let monitor = try await confirm("买显示器 1498")
        _ = try await confirm("显示器报销下来了 1400")   // 报的少一点

        let refreshed = try await store.fetchTransaction(monitor.id)
        XCTAssertEqual(refreshed?.reimbursement, .received, "关键词命中就该认出来")
    }

    /// 金额相同但**有两笔不同东西**：必须靠关键词挑对，不能贪图省事取最近的。
    func testSameAmountTwoItemsPicksTheOneNamedInTheSentence() async throws {
        let monitor = try await confirm("买显示器 1498")
        let phone = try await confirm("买手机 1498")   // 金额一样，东西不同

        _ = try await confirm("显示器的 1498 报销下来了")

        let refreshedMonitor = try await store.fetchTransaction(monitor.id)
        let refreshedPhone = try await store.fetchTransaction(phone.id)
        XCTAssertEqual(refreshedMonitor?.reimbursement, .received, "应按关键词冲显示器那笔")
        XCTAssertEqual(refreshedPhone?.reimbursement, .notApplicable, "不该误伤金额相同但不同东西的那笔")
    }

    /// **证据不足时不硬连**：金额不等、关键词也没命中 → 宁可不连，也不要连错。
    func testNoLinkWhenEvidenceIsInsufficient() async throws {
        _ = try await confirm("买显示器 1498")
        _ = try await confirm("买椅子 899")

        _ = try await confirm("报销到账 500")   // 金额对不上、也没说是什么

        let transactions = try await store.fetchTransactions()
        let expenses = transactions.filter { $0.type == .expense }
        XCTAssertTrue(expenses.allSatisfy { $0.reimbursement != .received },
                      "证据不足时不该猜一笔来冲抵——连错的代价是两笔账都错")
    }

    /// 抽出"是什么东西"的口径。
    func testSubjectKeywordsExtraction() {
        let keywords = ReimbursementContext.subjectKeywords(in: "之前买显示器的 1498 报销下来了")
        XCTAssertTrue(keywords.contains { $0.contains("显示器") }, "应抽出「显示器」：\(keywords)")

        // 噪声词不该出现
        for noise in ["报销", "到账", "之前"] {
            XCTAssertFalse(keywords.contains(noise), "「\(noise)」是噪声，不该当关键词：\(keywords)")
        }
        // 纯金额句抽不出东西
        XCTAssertTrue(ReimbursementContext.subjectKeywords(in: "报销到账 500").isEmpty,
                      "只说金额时没有可用的东西名")
    }

    /// 已被冲抵过的支出不再重复参与（否则一笔报销会反复冲同一笔）。
    func testAlreadyReceivedExpenseIsNotMatchedAgain() async throws {
        let monitor = try await confirm("买显示器 1498")
        _ = try await confirm("显示器报销下来了 1498")
        let firstRound = try await store.fetchTransaction(monitor.id)
        XCTAssertEqual(firstRound?.reimbursement, .received)

        _ = try await confirm("显示器又报销了 1498")   // 重复说一次
        let relations = try await store.fetchRelations(for: monitor.id)
        // 最多一条冲抵关系；不该再新增（扣掉可能的其它关系类型）
        let reimbursementLinks = relations.filter { $0.type == .reimbursementLink }
        XCTAssertLessThanOrEqual(reimbursementLinks.count, 1, "同一笔支出不该被重复冲抵")
    }
}

// MARK: - 待报销口径只有一处实现

/// 这条口径此前在 **App 与 Data 里各写了一份**，而"同一口径两处实现"
/// 是本项目多次出问题的地方：漂移的后果是**界面显示的数量与自动冲抵看到的集合不一致**。
final class ReimbursementQueryTests: XCTestCase {
    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func record(_ amountMinor: Int64, at offset: TimeInterval = 0) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: base.addingTimeInterval(offset), source: .manual
        ))
    }

    /// 存储层与纯函数必须给出**同一批**（这就是"唯一实现"的意义）。
    func testStoreAndPureQueryAgree() async throws {
        let first = try await record(200_000, at: -86_400)
        try await store.setReimbursement(transactionID: first.id, status: .pending)
        _ = try await record(50_000)   // 普通支出，不该进
        let second = try await record(80_000)
        try await store.setReimbursement(transactionID: second.id, status: .pending)

        let fromStore = try await store.fetchOutstandingReimbursements()
        let fromQuery = ReimbursementQuery.outstanding(in: try await store.fetchTransactions())
        XCTAssertEqual(fromStore.map(\.id), fromQuery.map(\.id),
                       "存储层与纯函数必须一致（否则界面数量与自动冲抵集合会不同）")
        XCTAssertEqual(fromStore.count, 2)
        // 倒序：最近垫的在前
        XCTAssertEqual(fromStore.first?.id, second.id)
    }

    /// 指纹与顺序无关，且集合变化就变（"表态后别再弹"依赖这条）。
    func testSignatureIsStableAndChangesWithSet() async throws {
        let first = try await record(200_000)
        try await store.setReimbursement(transactionID: first.id, status: .pending)
        let afterFirst = try await store.fetchTransactions()
        let one = ReimbursementQuery.signature(of: afterFirst)

        let second = try await record(80_000)
        try await store.setReimbursement(transactionID: second.id, status: .pending)
        let afterSecond = try await store.fetchTransactions()
        let two = ReimbursementQuery.signature(of: afterSecond)

        XCTAssertNotEqual(one, two, "多了一笔待报销，指纹必须变（否则不会再提醒）")
        // 同一集合重复取指纹必须一致
        XCTAssertEqual(two, ReimbursementQuery.signature(of: afterSecond))
    }

    /// 已收到/已放弃的**不进**待报销。
    func testReceivedAndWrittenOffAreExcluded() async throws {
        let received = try await record(200_000)
        try await store.setReimbursement(transactionID: received.id, status: .received)
        let writtenOff = try await record(90_000)
        try await store.setReimbursement(transactionID: writtenOff.id, status: .writtenOff)

        let outstanding = ReimbursementQuery.outstanding(in: try await store.fetchTransactions())
        XCTAssertTrue(outstanding.isEmpty, "已报/已放弃都不该留在待报销：\(outstanding.map(\.id))")
        let all = try await store.fetchTransactions()
        XCTAssertEqual(ReimbursementQuery.signature(of: all), "")
    }
}
