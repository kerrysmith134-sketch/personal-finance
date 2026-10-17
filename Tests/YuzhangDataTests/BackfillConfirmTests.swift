import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **补记的端到端**：说出/改出"昨天"，确认后账本里就真的是昨天。
///
/// 用户反馈：*"我昨天忘记停车费了，今天补记，应该自动日期到昨天，
/// 或者输出后我可以改日期"*。
///
/// 前一半（说"昨天"→解析成昨天）已验证。这一组验证**后一半**：
/// 用户把草稿上的日期改掉之后，确认入账的日期必须跟着改——
/// 否则"改了但存进去还是今天"，那是最让人失去信任的一类失败。
final class BackfillConfirmTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let today: Date = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar.date(from: DateComponents(year: 2026, month: 10, day: 14, hour: 12))!
    }()
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return calendar
    }

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            beneficiaries: store, learning: store,
            clock: FixedClock(today), timeZone: calendar.timeZone
        )
    }

    private func day(_ offset: Int) -> Date {
        calendar.date(byAdding: .day, value: offset, to: today)!
    }

    /// 说「昨天停车费 10」→ 账本里的日期就是昨天（不是今天）。
    func testSayingYesterdayRecordsYesterday() async throws {
        let draft = try await pipeline.draft(from: "昨天停车费 10")
        XCTAssertEqual(draft.resolvedDate.map { calendar.startOfDay(for: $0) },
                       calendar.startOfDay(for: day(-1)),
                       "解析出的日期应当是昨天")

        let transaction = try await pipeline.confirm(draft, rawInput: "昨天停车费 10", source: .text)
        XCTAssertEqual(calendar.startOfDay(for: transaction.occurredAt),
                       calendar.startOfDay(for: day(-1)),
                       "入账日期必须是昨天（说对了但存成今天就白说了）")
    }

    /// **改草稿上的日期** → 确认后必须跟着改。
    ///
    /// 这就是用户要的"输出后我可以改日期"。
    func testOverridingDraftDateChangesTheRecordedDate() async throws {
        // 原话没说日期 → 默认今天
        var draft = try await pipeline.draft(from: "停车费 10")
        XCTAssertEqual(draft.resolvedDate.map { calendar.startOfDay(for: $0) },
                       calendar.startOfDay(for: today), "没说日期时默认今天")

        // 用户在确认卡上把日期改成昨天（`updatePendingDraft` 就是这条路径）
        draft.resolvedDate = day(-1)
        let transaction = try await pipeline.confirm(draft, rawInput: "停车费 10", source: .text)

        XCTAssertEqual(calendar.startOfDay(for: transaction.occurredAt),
                       calendar.startOfDay(for: day(-1)),
                       "改了日期就必须按改后的存——否则'改了但没生效'最伤人")
        // 落库后再读一次，确认不是只在内存里对
        let reloaded = try await store.fetchTransaction(transaction.id)
        XCTAssertEqual(reloaded.map { calendar.startOfDay(for: $0.occurredAt) },
                       calendar.startOfDay(for: day(-1)))
    }

    /// 补记跨月：把日期改到上个月，那笔要算进**上个月**的统计。
    ///
    /// 这是"日期错了会让月度统计串期"的具体后果——也是为什么这个功能重要。
    func testBackfilledTransactionCountsInTheCorrectPeriod() async throws {
        var draft = try await pipeline.draft(from: "停车费 10")
        draft.resolvedDate = day(-40)   // 上个月
        let transaction = try await pipeline.confirm(draft, rawInput: "停车费 10", source: .text)

        let transactions = try await store.fetchTransactions()
        let backfilledDay = calendar.startOfDay(for: transaction.occurredAt)
        let thisMonth = DateInterval(
            start: calendar.date(from: calendar.dateComponents([.year, .month], from: today))!,
            end: calendar.date(byAdding: .month, value: 1,
                               to: calendar.date(from: calendar.dateComponents([.year, .month], from: today))!)!
        )
        let flowThisMonth = CashflowEngine.cashflow(
            transactions: transactions, period: thisMonth, currency: .cny
        )
        XCTAssertEqual(flowThisMonth.expenseMinor, 0,
                       "补记到上个月的账不该算进本月支出（日期错了就会串期）")
        XCTAssertLessThan(backfilledDay, thisMonth.start)
    }
}
