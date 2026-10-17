import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **传感器往返**（TDD）：从"用户说一句话"一路走到"库里真的有一条观察"。
///
/// 为什么必须测这一层：单测能证明 `CorrectionSensor` 算得对，
/// 也能证明 `InsightEngine` 挖得对，但**证明不了列名/映射/依赖装配是对的**。
/// 而这类错误在真实运行时是**静默的**——INSERT 输错一个列名、少传一个依赖，
/// 都只表现为"永远学不到东西"，界面一切正常。
///
/// 所以这里一路做到"从存储读回来断言"。
final class LearningSensorRoundTripTests: XCTestCase {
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

    private func pipeline(learning: any LearningObserver) -> RecordPipeline {
        RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: learning,
            clock: FixedClock(reference), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    /// 分类被改时，库里要有一条**带 category 变化**的观察。
    func testCorrectedCategoryLandsInStorageWithTheFieldChange() async throws {
        let pipeline = pipeline(learning: store)
        var draft = try await pipeline.draft(from: "瑞幸拿铁 15")
        let traffic = try await store.ensureCategory(named: "交通")
        draft.resolvedCategoryID = traffic.id   // 用户把「咖啡饮品」改成「交通」
        _ = try await pipeline.confirm(draft, rawInput: "瑞幸拿铁 15", source: .voice)

        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        let event = try XCTUnwrap(events.first, "确认一笔就该留下一条观察")
        XCTAssertEqual(event.modality, .voice, "要记住输入方式（用户点名的维度）")
        let categoryChange = try XCTUnwrap(
            event.changes.first { $0.field == "category" },
            "应当记录 category 的前后变化：\(event.changes.map(\.field))"
        )
        XCTAssertEqual(categoryChange.origin, .aiPrediction)
        XCTAssertEqual(categoryChange.after, "交通")
        XCTAssertTrue(event.isCorrection, "改变了 AI 给的分类，构成监督信号")
    }

    /// 用户**没改**时也要留一条观察（正确的样本同样有用：它是对照组）。
    ///
    /// 只记错误样本会让"出错率"永远等于 100%，永远无法判断改动有没有效。
    func testUncorrectedConfirmationStillRecordsAnObservation() async throws {
        let pipeline = pipeline(learning: store)
        let draft = try await pipeline.draft(from: "瑞幸拿铁 15")
        _ = try await pipeline.confirm(draft, rawInput: "瑞幸拿铁 15", source: .text)

        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        let event = try XCTUnwrap(events.first, "没改也要记——它是对照组")
        XCTAssertFalse(event.isCorrection, "没改就不算修正")
        XCTAssertEqual(event.modality, .text)
    }

    /// 三种输入方式都要能正确落到库里（用户明确要求"了解语音/打字/拍照"）。
    func testEachModalityIsPersistedCorrectly() async throws {
        let pipeline = pipeline(learning: store)
        for source in [TransactionSource.voice, .text, .receipt] {
            let draft = try await pipeline.draft(from: "午饭 25")
            _ = try await pipeline.confirm(draft, rawInput: "午饭 25", source: source)
        }
        let events = try await store.fetchLearningEvents(since: nil, limit: 10)
        XCTAssertEqual(Set(events.map(\.modality)), [.voice, .text, .receipt])
    }

    /// 字段级变化要能**多条一起**存回来（JSON 往返）。
    func testMultipleFieldChangesSurviveJSONRoundTrip() async throws {
        let event = LearningEvent(
            occurredAt: reference, subject: .transaction(UUID()),
            changes: [
                FieldChange(field: "amount", before: "1500", after: "5100", origin: .aiPrediction),
                FieldChange(field: "category", before: "咖啡饮品", after: "交通", origin: .aiPrediction),
                FieldChange(field: "merchant", before: "瑞幸", after: "瑞幸", origin: .rule),
            ],
            provenance: .observation, modality: .voice
        )
        try await store.recordLearningEvent(event)
        let read = try await store.fetchLearningEvents(since: nil, limit: 10)
        let restored = try XCTUnwrap(read.first)
        XCTAssertEqual(restored.changes.count, 3)
        XCTAssertEqual(restored.changes.map(\.field).sorted(), ["amount", "category", "merchant"])
        XCTAssertEqual(restored.changes.first { $0.field == "merchant" }?.origin, .rule)
        XCTAssertEqual(Set(restored.correctedFields), ["amount", "category"])
    }

    /// **完整链路**：观察落库 → 数据质量审查能看见它 → 假设进度开始累积。
    ///
    /// 这条是"攒数据"阶段最该有的验收：用户加了几笔之后，
    /// 「语账怎么学会的」里必须真的能看见进度，而不是永远显示 0。
    func testObservationsBecomeVisibleInDataQualityReview() async throws {
        let pipeline = pipeline(learning: store)
        // 记 3 笔都改分类（模拟"分类老要改"）
        for _ in 0..<3 {
            var draft = try await pipeline.draft(from: "瑞幸拿铁 15")
            let traffic = try await store.ensureCategory(named: "交通")
            draft.resolvedCategoryID = traffic.id
            _ = try await pipeline.confirm(draft, rawInput: "瑞幸拿铁 15", source: .voice)
        }
        let events = try await store.fetchLearningEvents(since: nil, limit: 100)
        let review = LearningDataQuality.review(events: events)

        XCTAssertEqual(review.totalEvents, 3)
        XCTAssertGreaterThan(review.signalEvents, 0, "进料口必须是通的")
        XCTAssertFalse(review.looksDisconnected)
        XCTAssertEqual(review.correctedEvents, 3, "三次都改了分类")
        XCTAssertTrue(review.byModality.contains { $0.modality == .voice && $0.total == 3 })
        XCTAssertFalse(review.hypotheses.isEmpty, "应当开始累积假设")
        XCTAssertEqual(review.hypotheses.first?.remaining, InsightEngine.minObservations - 3,
                       "要告诉用户还差几笔")
    }
}
