import XCTest
@testable import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 12 轮 TDD：**幂等键的语义**——挡住"手抖重复提交"，但不能挡住"真的又买了一次"。
///
/// 发现：`idempotencyKey = hash(rawInput | 当天)`，粒度是**一整天**。于是
/// 用户一天喝两杯咖啡、两次都说「咖啡 35」，第二杯会被判为重复而记不上。
/// 对记账 App 来说"同一句话在一天里出现两次"极其常见（两趟打车、两杯咖啡、两次地铁）。
final class IdempotencySemanticsTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
    }

    private func clock(_ date: Date) -> RecordPipeline {
        RecordPipeline(ledger: store, merchants: store, categories: store, clock: FixedClock(date))
    }

    private func draftAndConfirm(_ text: String, at date: Date) async throws -> Transaction? {
        let pipeline = clock(date)
        let draft = try await pipeline.draft(from: text)
        return try? await pipeline.confirm(draft, rawInput: text, source: .text)
    }

    /// 手抖重复提交（两秒内两次）→ 只入一笔。
    func testDoubleTapWithinSecondsRecordsOnce() async throws {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        _ = try await draftAndConfirm("咖啡 35", at: base)
        _ = try await draftAndConfirm("咖啡 35", at: base.addingTimeInterval(2))

        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 1, "两秒内的重复提交应被幂等挡住")
    }

    /// **真的又买了一杯**（十分钟后同样一句）→ 必须能记上（当前会失败）。
    func testSameTextLaterInTheDayRecordsAgain() async throws {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        _ = try await draftAndConfirm("咖啡 35", at: base)
        _ = try await draftAndConfirm("咖啡 35", at: base.addingTimeInterval(600))   // +10 分钟

        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 2, "同一天的第二杯咖啡必须能记上（不能整天都算重复）")
        XCTAssertEqual(all.reduce(Int64(0)) { $0 + $1.amount.minorUnits }, 7_000)
    }

    /// 第二天同样一句当然要能记。
    func testSameTextNextDayRecordsAgain() async throws {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        _ = try await draftAndConfirm("咖啡 35", at: base)
        _ = try await draftAndConfirm("咖啡 35", at: base.addingTimeInterval(86_400))
        let all = try await store.fetchTransactions()
        XCTAssertEqual(all.count, 2)
    }

    /// 幂等键不该把"整天"当粒度（源码级：窗口是显式常量，便于测试与解释）。
    func testIdempotencyWindowIsShortAndExplicit() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let a = RecordPipeline.idempotencyKey(rawInput: "咖啡 35", reference: base)
        let b = RecordPipeline.idempotencyKey(rawInput: "咖啡 35", reference: base.addingTimeInterval(600))
        XCTAssertNotEqual(a, b, "十分钟后不该复用同一把幂等键")
        let c = RecordPipeline.idempotencyKey(rawInput: "咖啡 35", reference: base.addingTimeInterval(3))
        XCTAssertEqual(a, c, "几秒内应视为同一次提交")
        XCTAssertGreaterThan(RecordPipeline.idempotencyWindow, 0)
        XCTAssertLessThanOrEqual(RecordPipeline.idempotencyWindow, 300, "窗口过长会把真实重复消费当成重复提交")
    }
}
