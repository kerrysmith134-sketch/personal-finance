import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **收敛性**（TDD，最后一轮）：系统真的会"越用越准"吗？
///
/// 前面的测试都在验证"某个环节对不对"。这一组问的是**整体性质**：
/// 用户持续纠正之后，同样的错误会不会变少（而不是原地打转）。
/// 这是"自进化"这个词唯一有意义的检验方式。
final class SelfEvolutionConvergenceTests: XCTestCase {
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

    /// **同一个说法纠正一次之后，下一次不需要再纠正**（学习生效）。
    ///
    /// 这是用户原话的核心期望："手动调整之后，AI 就应该学习并记住"。
    func testOneCorrectionPermanentlyFixesTheSamePhrase() async throws {
        // 刻意用一个**词典里没有**的类目：否则"第一次还没学会"这个前提不成立
        // （实测踩到：用「交通」会被词典的「滑板」直接命中，于是第一次就是对的）
        let target = try await store.ensureCategory(named: "母婴")

        // 第一次：系统不知怎么归类 → 用户改成母婴
        let first = try await pipeline.draft(from: "青桔折叠滑板车 3")
        XCTAssertNotEqual(first.resolvedCategoryID, target.id, "第一次应当还没学会")
        var adjusted = first
        adjusted.resolvedCategoryID = target.id
        _ = try await pipeline.confirm(adjusted, rawInput: "青桔折叠滑板车 3", source: .text)

        // 之后 5 次：都不该再需要纠正
        for index in 0..<5 {
            let text = "青桔折叠滑板车 \(3 + index)"
            let draft = try await pipeline.draft(from: text)
            XCTAssertEqual(draft.resolvedCategoryID, target.id,
                           "第 \(index + 1) 次复用应当已经学会（不需要再纠正）")
        }
    }

    /// 纠正的次数**不随时间增长**——否则就是原地打转（"总在学同一个东西"）。
    func testCorrectionCountDoesNotGrowForTheSamePhrase() async throws {
        let transport = try await store.ensureCategory(named: "母婴")
        var corrections = 0
        // 先教一次
        let teach = try await pipeline.draft(from: "阿米巴折叠车 3")
        var adjusted = teach
        adjusted.resolvedCategoryID = transport.id
        _ = try await pipeline.confirm(adjusted, rawInput: "阿米巴折叠车 3", source: .text)
        corrections += 1

        // 再用 20 次，统计还需要纠正几次
        for index in 0..<20 {
            let text = "阿米巴折叠车 \(3 + index)"
            let draft = try await pipeline.draft(from: text)
            if draft.resolvedCategoryID != transport.id { corrections += 1 }
        }
        XCTAssertEqual(corrections, 1, "只该纠正一次；之后不该再需要人工干预")
    }

    /// **学到的词能跨商户复用**（这是关键词级学习的全部价值），且也不会反复要求纠正。
    func testLearnedKeywordGeneralizesToOtherMerchantsWithoutReCorrection() async throws {
        let transport = try await store.ensureCategory(named: "母婴")
        // 教「折叠滑板车」这个词（从一次确认里学出来）
        let teach = try await pipeline.draft(from: "买了折叠滑板车 300")
        var adjusted = teach
        adjusted.resolvedCategoryID = transport.id
        _ = try await pipeline.confirm(adjusted, rawInput: "买了折叠滑板车 300", source: .text)

        // 换一个商户名，但含同一个词 → 应当自动对，且不需要纠正
        let other = try await pipeline.draft(from: "九号折叠滑板车 320")
        XCTAssertEqual(other.resolvedCategoryID, transport.id,
                       "跨商户复用应当生效（这是关键词级学习的价值）")
    }

    /// 观察数量与账目数量**长期一致**（不丢观察，也不重复记）。
    ///
    /// 这条防的是"记着记着就漏了"——那会让学习悄悄停在某个时间点。
    func testObservationCountStaysEqualToLedgerCountOverManyWrites() async throws {
        for index in 0..<25 {
            let text = "午饭 \(10 + index)"
            let draft = try await pipeline.draft(from: text)
            _ = try await pipeline.confirm(draft, rawInput: text, source: index % 2 == 0 ? .text : .voice)
        }
        let events = try await store.fetchLearningEvents(since: nil, limit: 1_000)
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(events.count, transactions.count)
        XCTAssertEqual(events.count, 25)
        // 两种输入方式都要被记到（用户点名的维度）
        XCTAssertEqual(Set(events.map(\.modality)), [.text, .voice])
    }

    /// 白说一句（没解析出金额）**不该**留下半条观察，也不该记账。
    func testFailedDraftLeavesNoObservationAndNoTransaction() async throws {
        // 没有金额 → 管线应当拒绝
        do {
            let draft = try await pipeline.draft(from: "今天心情不错")
            _ = try await pipeline.confirm(draft, rawInput: "今天心情不错", source: .text)
        } catch {
            // 期望抛错（缺金额）
        }
        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        let transactions = try await store.fetchTransactions()
        XCTAssertTrue(transactions.isEmpty, "没金额就不该记账")
        XCTAssertTrue(events.isEmpty, "没记成账就不该留下观察（否则会污染学习）")
    }
}
