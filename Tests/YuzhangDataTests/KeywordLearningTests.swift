import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **关键词级学习**：用户纠正一次分类后，同类说法下次必须自动归对。
///
/// 背景（2026-10-13 用户真机实测）：
///   · 「共享单车3元」判不出分类
///   · 「买打印机墨盒」不知道是数码
///   用户原话：**"手动调整之后，AI 就应该学习并记住，否则就要扩语料"**。
///
/// 这正是本文件的职责。两个手段都要有，而且**互不替代**：
///   1. **扩语料**（`Knowledge.categoryKeywords`）覆盖通用词——已由
///      `CategorizationCorpusTests` 的 12 条新语料锁住；
///   2. **学习**（本文件）覆盖"词典没预料到"的个人说法——用户改一次就记住。
///
/// 为什么学习必须是**关键词级**而不是商户级：商户级只覆盖同一个商户字符串。
/// 「共享单车」学到交通之后，「哈啰单车」是另一个商户，如果只有商户级学习就照样不认识。
final class KeywordLearningTests: XCTestCase {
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
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(reference), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    // MARK: 端到端：纠正一次 → 下次自动归对

    /// 核心场景：一个词典里没有的词，用户改一次分类后必须被记住。
    func testCorrectingCategoryTeachesFutureOccurrences() async throws {
        // 用一个**编造的词**，确保不是被内置词典救的（否则测不到学习）
        let novel = "青桔折叠滑板车"
        let transport = try await store.ensureCategory(named: "交通")

        // 第一次：确认入账时把分类**改成交通**（用户手动调整）
        var draft = try await pipeline.draft(from: "\(novel) 3")
        draft.resolvedCategoryID = transport.id
        _ = try await pipeline.confirm(draft, rawInput: "\(novel) 3", source: .manual)

        // 学到了吗
        let learned = try await store.fetchLearnedClassKeywords()
        XCTAssertTrue(learned.contains { $0.keyword == novel && $0.category == "交通" },
                      "整串应当被学到：\(learned)")

        // 第二次：同一说法，**这次不认识的那个词应当已命中交通**
        let again = try await pipeline.draft(from: "\(novel) 5")
        let category = try await store.findCategory(named: "交通")
        XCTAssertEqual(again.resolvedCategoryID, category?.id,
                       "上次纠正过，这次应当自动归到交通")
    }

    /// **跨商户**泛化：这才是"关键词级"相对"商户级"的价值所在。
    ///
    /// 用户纠正「买打印机墨盒」为数码后，下次只说「墨盒」也该归数码——
    /// 而"墨盒"并不是一个商户，商户级学习对此完全无能为力。
    func testLearnedSubTokenGeneralizesAcrossMerchants() async throws {
        let digital = try await store.ensureCategory(named: "数码")

        var first = try await pipeline.draft(from: "买打印机墨盒 89")
        first.resolvedCategoryID = digital.id
        _ = try await pipeline.confirm(first, rawInput: "买打印机墨盒 89", source: .manual)

        // 子词也应被学到（滑窗 2–6 字）
        let learned = try await store.fetchLearnedClassKeywords()
        XCTAssertTrue(learned.contains { $0.keyword == "墨盒" },
                      "子词「墨盒」应当被学到，才能跨商户复用：\(learned.map(\.keyword))")
    }

    /// 用户改了主意 → **覆盖**为新分类（最后一次意图优先），而不是留下两条互相矛盾。
    ///
    /// 输入刻意用不含停用词的词：「某某复合消费」里的"消费"是停用词（见
    /// `LearnedKeywordExtractor.stopwords`），会被正确拒绝，用它测不到覆盖语义。
    func testRecorrectingOverwritesPreviousLearning() async throws {
        let novel = "青桔折叠滑板车"
        let transport = try await store.ensureCategory(named: "交通")
        let digital = try await store.ensureCategory(named: "数码")

        var first = try await pipeline.draft(from: "\(novel) 10")
        first.resolvedCategoryID = transport.id
        _ = try await pipeline.confirm(first, rawInput: "\(novel) 10", source: .manual)

        var second = try await pipeline.draft(from: "\(novel) 20")
        second.resolvedCategoryID = digital.id
        _ = try await pipeline.confirm(second, rawInput: "\(novel) 20", source: .manual)

        let learned = try await store.fetchLearnedClassKeywords().filter { $0.keyword == novel }
        XCTAssertEqual(learned.count, 1, "同一个词只该有一行（keyword 是主键）")
        XCTAssertEqual(learned.first?.category, "数码", "应当覆盖为用户最后一次的选择")
    }

    /// 学到的词是**兜底**，不能抢内置词典的判定。
    ///
    /// 否则一旦把「单车」误学成别的分类，所有单车交易都会被永久带偏。
    func testLearnedKeywordDoesNotOverrideBuiltinDictionary() async throws {
        // 故意把「咖啡」学成交通（模拟一次错误纠正）
        try await store.memorizeClass(keyword: "咖啡", categoryName: "交通", sourceMerchant: "咖啡")
        let draft = try await pipeline.draft(from: "星巴克咖啡 35")
        let coffee = try await store.findCategory(named: "咖啡饮品")
        XCTAssertEqual(draft.resolvedCategoryID, coffee?.id,
                       "内置词典命中时，学到的词不该抢判定（个人偏好不能覆盖通用知识）")
    }

    /// 撤销学习后立即失效（Trust：用户能收回语账学到的东西）。
    func testRevokingLearningTakesEffectImmediately() async throws {
        let novel = "阿米巴共享设备"
        let transport = try await store.ensureCategory(named: "交通")
        var draft = try await pipeline.draft(from: "\(novel) 3")
        draft.resolvedCategoryID = transport.id
        _ = try await pipeline.confirm(draft, rawInput: "\(novel) 3", source: .manual)
        let before = try await store.fetchLearnedClassKeywords()
        XCTAssertTrue(before.contains { $0.keyword == novel })

        try await store.deleteLearnedClassKeyword(keyword: novel)
        let after = try await store.fetchLearnedClassKeywords()
        XCTAssertFalse(after.contains { $0.keyword == novel }, "撤销后不该还在")
    }

    // MARK: 抽词器自身的口径

    func testExtractorTakesWholeStringAndSubtokens() {
        let candidates = LearnedKeywordExtractor.candidates(from: "买打印机墨盒")
        XCTAssertTrue(candidates.contains("买打印机墨盒"))
        XCTAssertTrue(candidates.contains("打印机"))
        XCTAssertTrue(candidates.contains("墨盒"))
        // 长词排在前面（更具体优先，与解析器"同轮取最长"一致）
        XCTAssertGreaterThanOrEqual(candidates[0].count, candidates[candidates.count - 1].count)
    }

    /// 单字、纯数字、含型号数字的词都不学——它们歧义太大或不可复用。
    func testExtractorRejectsNoisyCandidates() {
        XCTAssertFalse(LearnedKeywordExtractor.isLearnable("车"), "单字不学")
        XCTAssertFalse(LearnedKeywordExtractor.isLearnable("123"), "纯数字不学")
        XCTAssertFalse(LearnedKeywordExtractor.isLearnable("墨盒803"), "含数字（更像型号）不学")
        XCTAssertFalse(LearnedKeywordExtractor.isLearnable("买了"), "动词不是类目词")
        XCTAssertTrue(LearnedKeywordExtractor.isLearnable("共享单车"))
    }

    func testExtractorOnLatinAndDigitsYieldsNothingUseful() {
        // 纯拉丁/数字串没有可学的中文类目词
        XCTAssertTrue(LearnedKeywordExtractor.candidates(from: "711").isEmpty)
        XCTAssertTrue(LearnedKeywordExtractor.candidates(from: "starbucks").isEmpty)
    }
}
