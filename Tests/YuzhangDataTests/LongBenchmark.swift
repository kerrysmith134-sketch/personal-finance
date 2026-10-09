import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// 10 万笔长跑基准（PRD §13.2「10 万笔交易无卡顿」）。
/// 默认跳过（本机/日常 CI 只跑 1 万笔阈内版）；由 YZ_LONG_BENCHMARK=1 激活，
/// GitHub Actions 每周定时任务运行。
final class LongBenchmark: XCTestCase {
    func test100kInsertAndReplay() async throws {
        guard ProcessInfo.processInfo.environment["YZ_LONG_BENCHMARK"] == "1" else {
            throw XCTSkip("YZ_LONG_BENCHMARK != 1，跳过长跑基准（CI 定时任务专用）")
        }
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "压测", type: .bank, currency: .cny)

        let insertStart = Date()
        for i in 0..<100_000 {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("long-\(i)"),
                type: .expense,
                amount: Money(unchecked: Int64(100 + i % 900), currency: .cny),
                accountID: account.id,
                occurredAt: Date(timeIntervalSince1970: 1_760_000_000 + Double(i)),
                source: .manual
            ))
        }
        let insertElapsed = Date().timeIntervalSince(insertStart)
        XCTAssertLessThan(insertElapsed, 900, "10 万笔入账耗 \(Int(insertElapsed))s")

        let replayStart = Date()
        let accounts = try await store.fetchAccounts()
        let events = try await store.fetchEvents()
        let state = try FinancialStateEngine.replay(
            accounts: accounts, events: events,
            ledgerVersion: try await store.currentLedgerVersion()
        )
        let replayElapsed = Date().timeIntervalSince(replayStart)
        XCTAssertLessThan(replayElapsed, 120, "10 万笔重放耗 \(Int(replayElapsed))s")

        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 100_000)
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, 100_000)
        XCTAssertNotNil(state.balance(of: account.id))

        print("[LongBenchmark] insert=\(Int(insertElapsed))s replay=\(Int(replayElapsed))s events=\(events.count)")
    }
}
