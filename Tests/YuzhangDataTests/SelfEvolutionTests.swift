import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **自学习 / 自进化 全链路**（TDD）。
///
/// 用户把这个系统的核心特征定为：
/// *"LLM 就像一个传感器，拿到数据，进行推理获得洞见，然后不断进化。"*
///
/// 所以这里端到端验证那条环：
///   用户改一次分类 → 观察被记下 → 挖出洞见 → 应用提案 → **回测证明有效/无效**。
final class SelfEvolutionTests: XCTestCase {
    private var store: LedgerStore!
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
    }

    private func event(
        _ modality: LearningEvent.Modality, field: String, wrong: Bool, at offset: TimeInterval = 0
    ) async throws {
        try await store.recordLearningEvent(LearningEvent(
            occurredAt: reference.addingTimeInterval(offset),
            subject: .utterance,
            changes: [FieldChange(
                field: field, before: "餐饮", after: wrong ? "交通" : "餐饮", origin: .aiPrediction
            )],
            provenance: .observation, modality: modality
        ))
    }

    // MARK: 传感器落库

    /// 观察能写进去、能读回来，且**字段级变化完整保留**。
    func testEventRoundTripsThroughStorage() async throws {
        try await store.recordLearningEvent(LearningEvent(
            occurredAt: reference, subject: .transaction(UUID()),
            changes: [
                FieldChange(field: "amount", before: "3500", after: "5300", origin: .aiPrediction),
                FieldChange(field: "category", before: "餐饮", after: "交通", origin: .aiPrediction),
            ],
            provenance: .observation, modality: .voice
        ))
        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.modality, .voice)
        XCTAssertEqual(events.first?.correctedFields.sorted(), ["amount", "category"])
    }

    /// 时间过滤要能用在回测上（改动前后分窗口）。
    func testTimeFilterSeparatesBeforeAndAfter() async throws {
        try await event(.voice, field: "amount", wrong: true, at: -1000)
        try await event(.voice, field: "amount", wrong: false, at: +1000)
        let before = try await store.fetchLearningEvents(since: nil, limit: 100)
            .filter { $0.occurredAt < reference }
        let after = try await store.fetchLearningEvents(since: nil, limit: 100)
            .filter { $0.occurredAt >= reference }
        XCTAssertEqual(before.count, 1)
        XCTAssertEqual(after.count, 1)
    }

    /// 应用记录能写/读，撤销标记生效。
    func testApplicationLifecycle() async throws {
        try await store.recordLearningApplication(LearningApplication(
            insightID: "field.amount", appliedAt: reference, actionJSON: "{}",
            target: 0.3, measuredField: "amount"
        ))
        let applied = try await store.fetchLearningApplications()
        XCTAssertEqual(applied.count, 1)
        XCTAssertNil(applied.first?.revertedAt)

        try await store.markLearningApplicationReverted(insightID: "field.amount", at: reference)
        let reverted = try await store.fetchLearningApplications()
        XCTAssertNotNil(reverted.first?.revertedAt, "撤销要能记下来（'反而变差了'的出口）")
    }

    // MARK: 全链路

    /// **完整的一圈**：观察 → 洞见 → 应用 → 回测判定有效。
    func testFullLoopFromObservationToVerifiedImprovement() async throws {
        // 改动前：语音记金额经常错（10 次错 8 次）
        for index in 0..<8 { try await event(.voice, field: "amount", wrong: true, at: Double(-1000 - index)) }
        for index in 0..<2 { try await event(.voice, field: "amount", wrong: false, at: Double(-900 - index)) }

        // 挖出洞见
        let beforeEvents = try await store.fetchLearningEvents(since: nil, limit: 1000)
        let insights = InsightEngine.mine(events: beforeEvents)
        let insight = try XCTUnwrap(insights.first { $0.kind == .fieldWeakness })
        XCTAssertTrue(insight.statement.contains("金额"))

        // 应用它的提案
        let proposal = try XCTUnwrap(insight.proposal)
        try await store.recordLearningApplication(LearningApplication(
            insightID: insight.id, appliedAt: reference,
            actionJSON: #"{"action":"adjustRouting"}"#, target: proposal.target,
            measuredField: proposal.measuredField
        ))

        // 改动后：出错少了（10 次错 1 次）
        for index in 0..<1 { try await event(.voice, field: "amount", wrong: true, at: Double(100 + index)) }
        for index in 0..<9 { try await event(.voice, field: "amount", wrong: false, at: Double(200 + index)) }

        let report = await SelfEvolutionEngine.report(observer: store)
        XCTAssertEqual(report.appliedCount, 1)
        let backtest = try XCTUnwrap(report.backtests.first)
        XCTAssertEqual(backtest.verdict, .improved, "出错率 80% → 10%，应判定有效")
        XCTAssertTrue(report.headline.contains("改进") || report.headline.contains("有效"),
                      "自述要能说清改进了什么：\(report.headline)")
        XCTAssertTrue(report.regressions.isEmpty)
    }

    /// **改坏了要能发现**：出错率上升 → 判定"反而变差"，并建议撤销。
    ///
    /// 这是"可靠"的关键一环：允许自己出错，但**必须发现**。
    func testLoopDetectsARegressionAndProposesRevert() async throws {
        for index in 0..<2 { try await event(.text, field: "category", wrong: true, at: Double(-100 - index)) }
        for index in 0..<8 { try await event(.text, field: "category", wrong: false, at: Double(-90 - index)) }
        try await store.recordLearningApplication(LearningApplication(
            insightID: "field.category", appliedAt: reference, actionJSON: "{}",
            target: 0.1, measuredField: "category"
        ))
        // 改动后反而变差：8 次错 6 次
        for index in 0..<6 { try await event(.text, field: "category", wrong: true, at: Double(100 + index)) }
        for index in 0..<2 { try await event(.text, field: "category", wrong: false, at: Double(200 + index)) }

        let report = await SelfEvolutionEngine.report(observer: store)
        let backtest = try XCTUnwrap(report.backtests.first)
        XCTAssertEqual(backtest.verdict, .regressed)
        XCTAssertTrue(backtest.shouldRevert)
        XCTAssertEqual(report.regressions.count, 1)
        XCTAssertTrue(report.headline.contains("变差"), "必须显眼地说出来：\(report.headline)")
    }

    /// 撤销过的应用**不再参与回测**（它已经不生效了，再测会把现状讲错）。
    func testRevertedApplicationsAreExcludedFromBacktest() async throws {
        try await store.recordLearningApplication(LearningApplication(
            insightID: "field.amount", appliedAt: reference, actionJSON: "{}",
            target: 0.1, measuredField: "amount"
        ))
        try await store.markLearningApplicationReverted(insightID: "field.amount", at: reference)

        let report = await SelfEvolutionEngine.report(observer: store)
        XCTAssertTrue(report.backtests.isEmpty)
        XCTAssertEqual(report.appliedCount, 0)
    }

    /// **没有任何观察时**，系统要承认"还在观察"，而不是编出一条结论。
    func testEmptyStateSaysItIsStillObserving() async throws {
        let report = await SelfEvolutionEngine.report(observer: store)
        XCTAssertTrue(report.insights.isEmpty)
        XCTAssertTrue(report.headline.contains("观察"), "样本不足时要如实说：\(report.headline)")
    }

    /// 通过 `RecordPipeline` 记账时，观察**自动被记下**（传感器真的接上了，不是死代码）。
    func testConfirmingThroughPipelineRecordsAnObservation() async throws {
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(reference), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let draft = try await pipeline.draft(from: "给儿子买书 68")
        _ = try await pipeline.confirm(draft, rawInput: "给儿子买书 68", source: .voice)

        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        XCTAssertEqual(events.count, 1, "确认一笔就该留下一条观察")
        XCTAssertEqual(events.first?.modality, .voice, "要记住用户是用语音说的")
    }

    /// 观察失败**绝不能影响记账**（旁路必须真是旁路）。
    func testObservationFailureNeverBlocksRecording() async throws {
        // 用一个"写观察必炸"的替身
        struct ExplodingObserver: LearningObserver {
            func recordLearningEvent(_ event: LearningEvent) async throws {
                throw LedgerError.invalidAmount
            }
        }
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: ExplodingObserver(),
            clock: FixedClock(reference), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let draft = try await pipeline.draft(from: "午饭 25")
        let transaction = try await pipeline.confirm(draft, rawInput: "午饭 25", source: .text)
        XCTAssertEqual(transaction.amount.minorUnits, 2_500, "观察写失败也必须记成账")

        let stored = try await store.fetchTransaction(transaction.id)
        XCTAssertNotNil(stored, "账本里要真的有这笔")
    }
}

// MARK: - QA 采样器（TDD）

/// 采样器存在的理由是"跨天真实数据在开发阶段拿不到"。
/// 但它必须**不能自欺**：数据要能分清是样本、要能一键清掉。
final class LearningSampleLoaderTests: XCTestCase {
    private var store: LedgerStore!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
    }

    /// 样本要能触发**回测**与**假设进度**两种呈现，并如实呈现"改善但未达标"。
    func testSampleProducesAnHonestBacktestAndHypothesisProgress() async throws {
        try await LearningSampleLoader.load(observer: store, now: now)
        let report = await SelfEvolutionEngine.report(observer: store)

        XCTAssertEqual(report.appliedCount, 1, "样本里有一条已应用的改动")
        let backtest = try XCTUnwrap(report.backtests.first)

        // **如实报告**：出错率从 67% 降到 30%，但目标是 25% —— 没达标就是没达标。
        // 这是可靠性的一半：不许把"有进步"讲成"已达标"。
        XCTAssertEqual(backtest.verdict, .notImproved,
                       "改善但未达标应当如实说：\(backtest.beforeRate) → \(backtest.afterRate)（目标 \(backtest.target)）")
        XCTAssertFalse(backtest.shouldRevert, "没达标不等于要撤销")

        // 另一半：改动后出错已少于不出错 → **不该继续把它当弱点报警**（问题基本解决了）。
        XCTAssertFalse(
            report.insights.contains { $0.kind == .modalityWeakness && $0.statement.contains("语音") },
            "出错率已低于门槛就不该继续报警：\(report.insights.map(\.statement))"
        )

        // 但用户仍要知道"这事还没彻底好"——假设进度里必须还看得见它。
        let events = try await store.fetchLearningEvents(since: nil, limit: 1_000)
        let review = LearningDataQuality.review(events: events)
        XCTAssertTrue(review.hypotheses.contains { $0.id.contains("amount") },
                      "残余问题应当仍出现在「正在攒证据」里：\(review.hypotheses.map(\.id))")
        XCTAssertTrue(report.headline.contains("正在看") || report.headline.contains("改进"),
                      "自述要如实描述「改了但还在看结果」：\(report.headline)")
    }

    /// 样本里要有**没达到门槛**的假设（打字分类只错 1 次），
    /// 这样才能验证"样本不够时不吹成结论"。
    func testSampleAlsoContainsAnImmatureHypothesis() async throws {
        try await LearningSampleLoader.load(observer: store, now: now)
        let events = try await store.fetchLearningEvents(since: nil, limit: 1_000)
        let review = LearningDataQuality.review(events: events)
        XCTAssertTrue(review.hypotheses.contains { !$0.isReady },
                      "应当有'还差几笔'的假设，用来验证门槛确实在起作用")
    }

    /// **数据要能分清是样本还是真实使用**——否则用户会把合成洞见当真学到的。
    func testSampleIsDistinguishableFromRealData() async throws {
        // 加载前是空的
        let before = try await store.fetchLearningEvents(since: nil, limit: 1_000)
        XCTAssertTrue(before.isEmpty)

        try await LearningSampleLoader.load(observer: store, now: now)
        let sample = try await store.fetchLearningEvents(since: nil, limit: 1_000)
        XCTAssertFalse(sample.isEmpty, "样本应当灌进去了")

        // 标记位由调用方（App）持有；采样器负责提供 key，且**不把标记写进事件**（那会污染口径）
        XCTAssertFalse(LearningSampleLoader.markerKey.isEmpty)
        XCTAssertTrue(sample.allSatisfy { $0.provenance == .observation },
                      "样本事件不该伪装成账本事实")
    }

    /// **一键清掉**：样本绝不能污染真实学习。
    func testClearingRemovesSamplesWithoutTouchingTheLedger() async throws {
        // 先记一笔真账
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true
        )
        let account = try await store.fetchAccounts()[0]
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("keep-me"), type: .expense,
            amount: Money(unchecked: 2_500, currency: .cny), accountID: account.id,
            occurredAt: now, source: .text
        ))
        try await LearningSampleLoader.load(observer: store, now: now)

        try await store.clearLearningData()

        let events = try await store.fetchLearningEvents(since: nil, limit: 1_000)
        XCTAssertTrue(events.isEmpty, "学习数据要清干净")
        let applications = try await store.fetchLearningApplications()
        XCTAssertTrue(applications.isEmpty, "应用记录也要清掉")

        // **账本一笔都不能少**——"让系统忘掉学到的"与"删掉记账"是两件事
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "清学习数据绝不能动账本")
        XCTAssertEqual(transactions.first?.amount.minorUnits, 2_500)
    }
}
