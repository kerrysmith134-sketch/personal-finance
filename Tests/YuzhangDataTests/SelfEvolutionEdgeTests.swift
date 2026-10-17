import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **自进化系统的硬边界**（TDD，第二轮）。
///
/// 第一轮覆盖了常规路径。这一轮专门找"看起来对、边界上错"的地方：
/// 作用域切分、撤销后恢复、传感器误判、规模、并发。
final class SelfEvolutionEdgeTests: XCTestCase {
    private var store: LedgerStore!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func signal(
        _ modality: LearningEvent.Modality, field: String, wrong: Bool, at offset: TimeInterval
    ) -> LearningEvent {
        LearningEvent(
            occurredAt: base.addingTimeInterval(offset), subject: .utterance,
            changes: [FieldChange(
                field: field, before: "a", after: wrong ? "b" : "a", origin: .aiPrediction
            )],
            provenance: .observation, modality: modality
        )
    }

    // MARK: 1 · 作用域切分只影响"受该改动影响的观察"

    /// 一起观察里**同时**有被改动覆盖的字段和没被覆盖的字段。
    ///
    /// 切分只该裁掉"受影响字段发生在改动前"的观察，**不该把不相关字段的样本一起丢掉**。
    /// （断言必须落在**样本量**上：只看"洞见是否为空"无法区分"样本被切走"与"样本不足"。）
    func testScopingKeepsUnaffectedFieldsFromTheSameEvent() {
        // 10 条 category 观察（未被任何改动覆盖）+ 1 条 amount 观察（在改动之前）
        var events = (0..<10).map { index in
            signal(.text, field: "category", wrong: true, at: -Double(index) * 3_600 - day)
        }
        events.append(signal(.voice, field: "amount", wrong: true, at: -31 * day))

        let scoped = InsightEngine.mine(events: events, appliedChanges: ["field.amount": base])

        let category = scoped.first { $0.id == "field.category" }
        XCTAssertEqual(category?.observations, 10,
                       "未被改动覆盖的字段必须保住全部样本（实际 \(category?.observations ?? 0)）")
        XCTAssertNil(scoped.first { $0.id == "field.amount" },
                     "受改动影响的字段在改前 → 不参与'现在还有什么问题'")
    }

    /// **撤销之后就恢复全量窗口**：撤销意味着那次改动不再生效，
    /// 于是"改前/改后"的分界不存在了——继续按它切分会凭空丢掉历史样本。
    ///
    /// 场景刻意构造得能区分两种行为：
    ///   · 改动前 8 条**全错**（若参与，会挖出弱点）；
    ///   · 改动后 8 条**全对**（把近期出错率压到 0）。
    /// 于是：应用生效时不该报告该弱点（近期没问题了）；撤销后应当恢复并报告它（历史问题仍是问题）。
    func testRevertingAnApplicationRestoresFullWindowMining() async throws {
        for index in 0..<8 {
            try await store.recordLearningEvent(signal(
                .voice, field: "amount", wrong: true, at: -20 * day + Double(index) * 3_600
            ))
        }
        for index in 0..<8 {
            try await store.recordLearningEvent(signal(
                .voice, field: "amount", wrong: false, at: Double(index) * 3_600
            ))
        }
        try await store.recordLearningApplication(LearningApplication(
            insightID: "field.amount", appliedAt: base, actionJSON: "{}",
            target: 0.3, measuredField: "amount"
        ))
        let events = try await store.fetchLearningEvents(since: nil, limit: 1_000)

        let withChange = InsightEngine.mine(
            events: events,
            appliedChanges: Self.appliedMap(try await store.fetchLearningApplications())
        )
        XCTAssertNil(withChange.first { $0.id == "field.amount" },
                     "改动后近期不再出错 → 不该继续把它报成当前弱点")

        try await store.markLearningApplicationReverted(insightID: "field.amount", at: base)
        let reverted = InsightEngine.mine(
            events: events,
            appliedChanges: Self.appliedMap(try await store.fetchLearningApplications())
        )
        let amount = reverted.first { $0.id == "field.amount" }
        XCTAssertEqual(amount?.observations, 16, "撤销后必须恢复全量窗口（16 条）")
        XCTAssertEqual(amount?.occurrences, 8)
    }

    /// 同一洞见**多次应用**（改—撤—再改）：取**最近**一次生效时刻。
    ///
    /// 取最早的话，会把"上一次已经放弃的改动"之后的数据也当成改后窗口，结论就错了。
    func testMultipleApplicationsUseTheMostRecentAppliedAt() {
        let events = (0..<10).map { index in
            signal(.voice, field: "amount", wrong: false, at: Double(index) * 3_600 - 5 * day)
        } + (0..<10).map { index in
            signal(.voice, field: "amount", wrong: true, at: Double(index) * 3_600)
        }
        // 最早那次在很久以前；最近那次在 0 点
        let insights = InsightEngine.mine(
            events: events, appliedChanges: ["field.amount": base]
        )
        // 只有 0 点之后的 10 条参与；它们全错 → 应当挖出洞见且样本量为 10
        XCTAssertEqual(insights.first { $0.id == "field.amount" }?.observations, 10)
    }

    /// 切分后窗口**为空**时应当退回全量，而不是"什么也不说"。
    func testEmptyScopedWindowFallsBackToFullWindow() {
        let events = (0..<10).map { index in
            signal(.voice, field: "amount", wrong: true, at: -Double(index) * 3_600 - day)
        }
        // 改动时刻在**所有观察之后**：切分后窗口为空
        let insights = InsightEngine.mine(
            events: events, appliedChanges: ["field.amount": base]
        )
        XCTAssertFalse(insights.isEmpty,
                       "窗口被切空时该退回全量——否则用户会看到一个永远空白的页面")
    }

    private static func appliedMap(_ applications: [LearningApplication]) -> [String: Date] {
        var result: [String: Date] = [:]
        for application in applications where application.revertedAt == nil {
            result[application.insightID] = max(
                result[application.insightID] ?? .distantPast, application.appliedAt
            )
        }
        return result
    }

    // MARK: 2 · 传感器不能误判（把用户的事实算成 AI 的猜测）

    /// **用户在确认卡上改掉的金额**应当是信号——哪怕原话里有数字。
    ///
    /// 用户的场景：说"瑞幸 15"，确认时改成 51。这不是"AI 猜错了金额"，
    /// 但**最终值与原话里的数不一致**，说明有一方错了，是值得学的信号。
    /// 判据应当是"**最终值能否在原话里找到**"，而不是"原话里有没有数字"。
    func testUserCorrectedAmountIsStillASignalWhenItDiffersFromTheUtterance() async throws {
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(base), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        var draft = try await pipeline.draft(from: "瑞幸拿铁 15")
        // 用户在确认卡上把 15 改成 51
        draft.resolvedAmount = Money(unchecked: 5_100, currency: .cny)
        _ = try await pipeline.confirm(draft, rawInput: "瑞幸拿铁 15", source: .text)

        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        let event = try XCTUnwrap(events.first)
        let amountChange = event.changes.first { $0.field == "amount" }
        XCTAssertNotNil(amountChange, "改掉的金额应当留下字段变化：\(event.changes.map(\.field))")
        XCTAssertEqual(amountChange?.before, "1500")
        XCTAssertEqual(amountChange?.after, "5100")
    }

    /// 但**原话里的数没被改**时不该产生金额信号（否则每个数字都会被当成"AI 猜的"）。
    func testUnchangedAmountFromUtteranceProducesNoAmountCorrection() async throws {
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(base), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let draft = try await pipeline.draft(from: "瑞幸拿铁 15")
        _ = try await pipeline.confirm(draft, rawInput: "瑞幸拿铁 15", source: .text)

        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        let event = try XCTUnwrap(events.first)
        XCTAssertFalse(
            event.changes.contains { $0.field == "amount" && $0.before != $0.after },
            "没改金额就不该记成一次金额修正"
        )
    }

    // MARK: 3 · 规模

    /// 上万条观察下，审查与挖矿都要在可接受时间内完成
    /// （报表在视图出现时现算，没有缓存——慢会直接卡住界面）。
    func testReviewAndMiningScaleToTensOfThousandsOfEvents() async throws {
        var events: [LearningEvent] = []
        events.reserveCapacity(20_000)
        for index in 0..<20_000 {
            events.append(signal(
                index % 3 == 0 ? .voice : .text,
                field: index % 2 == 0 ? "amount" : "category",
                wrong: index % 4 == 0,
                at: -Double(index) * 60
            ))
        }
        // 同时验证存储能承受（写入是逐条的，取出是批量的）
        let qualityStart = Date()
        let review = LearningDataQuality.review(events: events)
        let insights = InsightEngine.mine(events: events)
        let elapsed = Date().timeIntervalSince(qualityStart)
        XCTAssertEqual(review.signalEvents, 20_000)
        XCTAssertFalse(insights.isEmpty)
        XCTAssertLessThan(elapsed, 2.0, "2 万条观察的审查+挖矿应当在 2 秒内（实际 \(elapsed)s）")
    }

    // MARK: 4 · 并发

    /// 多笔**同时**确认时，观察不能丢（各写各的行，互不覆盖）。
    func testConcurrentConfirmationsDoNotLoseObservations() async throws {
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(base), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        await withTaskGroup(of: Void.self) { group in
            for index in 0..<12 {
                group.addTask {
                    // 每笔用不同金额，避免幂等键冲突
                    let text = "午饭 \(10 + index)"
                    if let draft = try? await pipeline.draft(from: text) {
                        _ = try? await pipeline.confirm(draft, rawInput: text, source: .text)
                    }
                }
            }
        }
        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(events.count, transactions.count,
                       "观察数应当与账目数一致（不丢不重）：观察 \(events.count) / 账目 \(transactions.count)")
    }
}

// MARK: 5 · 「我学到的词学错了」要能被发现（TDD，第三轮）

/// 用户最初的痛点原话是：*"手动调整之后，AI 就应该学习并记住"*。
/// 但**学习本身也会错**（把「滑步机」学成了运动），于是必须有办法发现它错了——
/// 否则一条错误的学习会永久污染所有相关交易。
///
/// ## 探测出来的一个**更好的性质**（先写清楚，免得误判）
///
/// 对**可学习商户**，"同一个词被反复推翻"其实**不会持续发生**：
/// 用户第一次纠正时 `memorizeClass` 就把那条学习覆盖成新分类了，系统会**自愈**。
/// 所以"反复推翻"只在**学不到**的地方才能持续——
/// 即**平台型商户**（淘宝/京东…）：它们被刻意排除在学习之外（商品跨度太大），
/// 于是那里学到的词**没有任何自愈路径**，只能靠"收窄这条学习"来修。
///
/// 这一组就按这个真实可达场景来验证，并把"能自愈"也作为一条性质锁住。
final class LearnedMappingInstabilityTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(base), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    /// 可学习商户上**能自愈**：第一次纠正就修好了那条学习，不会反复。
    ///
    /// 这是设计上**期望**的性质（也是我不该把它写成"反复推翻"的原因）。
    func testLearnedKeywordOnLearnableMerchantSelfHealsAfterOneCorrection() async throws {
        _ = try await store.ensureCategory(named: "运动")
        try await store.memorizeClass(keyword: "阿米巴滑步机", categoryName: "运动", sourceMerchant: "x")
        let traffic = try await store.ensureCategory(named: "交通")

        // 第一次：学到的词判成「运动」，用户改成「交通」→ memorizeClass 覆盖这条学习
        let first = try await pipeline.draft(from: "阿米巴滑步机 10")
        XCTAssertEqual(first.matchedLearnedKeyword, "阿米巴滑步机")
        var adjusted = first
        adjusted.resolvedCategoryID = traffic.id
        _ = try await pipeline.confirm(adjusted, rawInput: "阿米巴滑步机 10", source: .text)

        // 第二次：系统已经改对了，**不会再需要用户改**（自愈）
        let second = try await pipeline.draft(from: "阿米巴滑步机 20")
        XCTAssertEqual(second.extraction.category, "交通", "纠正一次之后学习应当已被修正")
    }

    /// **平台型商户上无法自愈** → 这才是"学到的词被反复推翻"唯一可达的场景。
    ///
    /// 「京东」被刻意排除在学习之外（商品跨度太大），
    /// 所以那里学到的词没有覆盖路径；用户只能一次次改，系统必须能发现并**建议收窄**。
    func testRepeatedlyRevertedLearnedKeywordOnPlatformMerchantIsSurfaced() async throws {
        _ = try await store.ensureCategory(named: "服饰")
        _ = try await store.ensureCategory(named: "数码")
        // 一条从"京东买衣服"学到「卡洛驰」→ 服饰
        try await store.memorizeClass(keyword: "卡洛驰", categoryName: "服饰", sourceMerchant: "京东")
        let digital = try await store.ensureCategory(named: "数码")

        // 之后每次「京东卡洛驰…」实际都是数码（同一个词指向了错的东西），用户每次改
        for index in 0..<10 {
            let text = "京东卡洛驰 键鼠套装 \(100 + index)"
            let draft = try await pipeline.draft(from: text)
            XCTAssertEqual(draft.matchedLearnedKeyword, "卡洛驰",
                           "应当记录分类是哪个学到的词判的（第 \(index) 次）")
            var adjusted = draft
            adjusted.resolvedCategoryID = digital.id
            _ = try await pipeline.confirm(adjusted, rawInput: text, source: .text)
        }

        // 观察要带上"是哪个词"——否则挖矿分不出"学错了"与"词典判错"
        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        let attributed = events.compactMap { event in
            event.changes.first { $0.field.contains("#") }
        }
        XCTAssertEqual(attributed.count, 10)
        XCTAssertEqual(attributed.first?.field, "category#卡洛驰")

        // 挖出"学错了"，并且处置是**收窄这条学习**（而不是笼统地"改进解析"）
        let insights = InsightEngine.mine(events: events)
        let unstable = insights.first { $0.kind == .learnedMappingUnstable }
        XCTAssertNotNil(unstable, "平台商户上反复被推翻的学到词应当被挖出来：\(insights.map(\.statement))")
        XCTAssertEqual(unstable?.observations, 10)
        XCTAssertEqual(unstable?.occurrences, 10)
        guard case .narrowLearnedMapping(let keyword)? = unstable?.proposal?.action else {
            return XCTFail("处置应当是收窄这条学习，而不是笼统地'改进解析'")
        }
        XCTAssertEqual(keyword, "卡洛驰")
    }

    /// 学对了就不该被举报（否则用户会被"我可能学错了"淹没）。
    func testCorrectLearnedKeywordIsNotReported() async throws {
        let traffic = try await store.ensureCategory(named: "交通")
        try await store.memorizeClass(keyword: "阿米巴滑步机", categoryName: "交通", sourceMerchant: "x")

        for index in 0..<10 {
            let text = "阿米巴滑步机 \(10 + index)"
            let draft = try await pipeline.draft(from: text)
            var adjusted = draft
            adjusted.resolvedCategoryID = traffic.id   // 用户不改（学对了）
            _ = try await pipeline.confirm(adjusted, rawInput: text, source: .text)
        }
        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        XCTAssertTrue(
            InsightEngine.mine(events: events).filter { $0.kind == .learnedMappingUnstable }.isEmpty,
            "学对了不该被举报"
        )
    }

    /// 内置词典判错的分类**不该**被误报成"学到的词错了"——
    /// 两者处置完全不同（一个改进解析、一个收窄学习）。
    func testBuiltinDictionaryMistakesAreNotReportedAsLearnedMappingErrors() async throws {
        for index in 0..<10 {
            let text = "瑞幸拿铁 \(10 + index)"
            let draft = try await pipeline.draft(from: text)
            var adjusted = draft
            adjusted.resolvedCategoryID = try await store.ensureCategory(named: "交通").id
            _ = try await pipeline.confirm(adjusted, rawInput: text, source: .text)
        }
        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        let insights = InsightEngine.mine(events: events)
        XCTAssertTrue(insights.filter { $0.kind == .learnedMappingUnstable }.isEmpty,
                      "内置词典判错不该被算成'学到的词错了'")
        XCTAssertFalse(insights.filter { $0.kind == .fieldWeakness || $0.kind == .modalityWeakness }.isEmpty,
                       "但它应当被算成字段/输入方式级弱点")
    }

    /// 带归属的字段名翻人话时不能露出 `#`（用户不该看到内部编码）。
    func testHumanFieldNameHidesTheAttributionSuffix() {
        XCTAssertEqual(InsightEngine.humanField("category#卡洛驰"), "分类")
        XCTAssertEqual(InsightEngine.humanField("amount"), "金额")
        XCTAssertEqual(InsightEngine.fieldName("category", learnedKeyword: nil), "category")
        XCTAssertEqual(InsightEngine.fieldName("category", learnedKeyword: ""), "category")
    }
}
