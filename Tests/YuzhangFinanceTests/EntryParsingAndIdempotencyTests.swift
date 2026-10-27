import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// B-01：分段解析里没读出金额的句子必须被报告，而不是静默丢弃。
final class EntryParsingSkipReportingTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    /// "午饭 30，晚饭 55，打车回家" → 两笔草稿 + 一句没金额的片段被报告。
    ///
    /// 注意切分规则：只有**至少两句带金额**时才会分段（否则整句按一笔处理），
    /// 所以这里必须给两句有效金额，第三句才会进入"被丢弃但要上报"的路径。
    func testSegmentWithoutAmountIsReportedAsSkipped() async throws {
        let result = try await pipeline.draftEntriesReporting(from: "午饭 30，晚饭 55，打车回家")
        XCTAssertEqual(result.drafts.count, 2, "两句带金额的成笔")
        XCTAssertFalse(result.skippedSegments.isEmpty, "没金额的那句必须被报告")
        XCTAssertTrue(result.skippedSegments.joined().contains("打车"), "\(result.skippedSegments)")
    }

    /// 全部能解析时不应有跳过项。
    func testAllSegmentsParseWithoutSkips() async throws {
        let result = try await pipeline.draftEntriesReporting(from: "午饭 30，晚饭 55")
        XCTAssertEqual(result.drafts.count, 2)
        XCTAssertTrue(result.skippedSegments.isEmpty)
    }
}

/// B-02：确认幂等键必须绑定**最终内容**——改了金额再确认不能被当作"重复"吞掉。
final class ConfirmContentIdempotencyTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    private func confirm(_ text: String, amountMinor: Int64) async throws -> YuzhangDomain.Transaction {
        var draft = try await pipeline.draft(from: text)
        draft.resolvedAmount = Money(unchecked: amountMinor, currency: .cny)
        return try await pipeline.confirm(draft, rawInput: text, source: .text)
    }

    /// 同内容重复确认 → 幂等命中，仅一笔。
    func testSameContentRetryIsIdempotent() async throws {
        let first = try await confirm("买咖啡", amountMinor: 3_500)
        let second = try await confirm("买咖啡", amountMinor: 3_500)
        XCTAssertEqual(first.id, second.id, "同内容重试应命中同一笔")
        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 1)
    }

    /// **内容变了**（用户把 35 改成 50）→ 必须记成新的一笔，而不是返回旧交易。
    func testEditedAmountIsRecordedAsNewInsteadOfSwallowed() async throws {
        let first = try await confirm("买咖啡", amountMinor: 3_500)
        let edited = try await confirm("买咖啡", amountMinor: 5_000)
        XCTAssertNotEqual(first.id, edited.id, "改了金额是另一笔事实，不能被幂等吞掉")
        XCTAssertEqual(edited.amount.minorUnits, 5_000)
        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 2)
    }
}
