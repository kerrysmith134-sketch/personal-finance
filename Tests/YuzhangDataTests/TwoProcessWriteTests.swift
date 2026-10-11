import XCTest
import YuzhangFinance
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 33 轮 TDD：**两个实例写同一个库**（App 与 Siri 各自持有 LedgerStore，是同一个 SQLite 文件）。
///
/// 真实场景：用户先在 App 里记账，随后对 Siri 说"记一笔"，两个 `LedgerStore` 同时存在。
/// 需要成立的三件事：① 两边的写入都留得住；② 同一个幂等键在两边只落一笔；
/// ③ 一边写完之后，另一边**重新读**能看到（WAL 跨连接可见，但缓存必须重取）。
final class TwoProcessWriteTests: XCTestCase {
    private var directory: URL!
    private var path: String!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("two-proc-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        path = directory.appendingPathComponent("yuzhang.sqlite").path
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeReadyStore() async throws -> (LedgerStore, Account) {
        let store = try LedgerStore(path: path)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 0, isDefault: true
        )
        return (store, account)
    }

    /// 两个实例各写若干笔 → 两边都能读到**全部**（不是各看一半）。
    func testWritesFromBothInstancesAreVisibleToBoth() async throws {
        let (appStore, account) = try await makeReadyStore()
        let siriStore = try LedgerStore(path: path)     // 第二个实例（模拟 Siri 进程）

        // App 先写 3 笔
        for index in 0..<3 {
            _ = try await appStore.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("app-\(index)"), type: .expense,
                amount: Money(unchecked: 1_000, currency: .cny), accountID: account.id,
                occurredAt: ref.addingTimeInterval(Double(index)), source: .text
            ))
        }
        // Siri 再写 2 笔
        for index in 0..<2 {
            _ = try await siriStore.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("siri-\(index)"), type: .expense,
                amount: Money(unchecked: 2_000, currency: .cny), accountID: account.id,
                occurredAt: ref.addingTimeInterval(Double(index) + 10), source: .siri
            ))
        }

        let fromApp = try await appStore.fetchTransactions()
        let fromSiri = try await siriStore.fetchTransactions()
        XCTAssertEqual(fromApp.count, 5, "App 侧应看到两个实例写的全部")
        XCTAssertEqual(fromSiri.count, 5, "Siri 侧应看到两个实例写的全部")
        XCTAssertEqual(fromApp.filter { $0.source == .siri }.count, 2, "来源标注要区分")
    }

    /// 同一幂等键在两个实例上重放 → 只落一笔（跨实例幂等）。
    func testIdempotencyHoldsAcrossInstances() async throws {
        let (appStore, account) = try await makeReadyStore()
        let siriStore = try LedgerStore(path: path)
        let key = IdempotencyKey("same-sentence")

        _ = try await appStore.record(LedgerRecordCommand(
            idempotencyKey: key, type: .expense, amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account.id, occurredAt: ref, source: .text
        ))
        _ = try await siriStore.record(LedgerRecordCommand(
            idempotencyKey: key, type: .expense, amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account.id, occurredAt: ref, source: .siri
        ))

        let all = try await siriStore.fetchTransactions()
        XCTAssertEqual(all.count, 1, "同键跨实例只能有一笔：\(all.map { $0.source.rawValue })")
    }

    /// 账本版本跨实例单调递增（两边看到的是同一个版本序列）。
    func testLedgerVersionIsSharedAcrossInstances() async throws {
        let (appStore, account) = try await makeReadyStore()
        let siriStore = try LedgerStore(path: path)

        let v0 = try await appStore.currentLedgerVersion()
        _ = try await siriStore.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("v-1"), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny), accountID: account.id,
            occurredAt: ref, source: .siri
        ))
        let fromApp = try await appStore.currentLedgerVersion()
        XCTAssertEqual(fromApp, v0 + 1, "App 侧要看到 Siri 写入推高的版本（否则重放/缓存会错）")
    }

    /// 并发写（两个实例同时写）不能丢、不能撞主键。
    func testConcurrentWritesFromBothInstancesAllLand() async throws {
        let (appStore, account) = try await makeReadyStore()
        let siriStore = try LedgerStore(path: path)
        let occurredAt = ref
        let accountID = account.id

        async let appWrites: [Bool] = withTaskGroup(of: Bool.self) { group in
            for index in 0..<10 {
                group.addTask {
                    (try? await appStore.record(LedgerRecordCommand(
                        idempotencyKey: IdempotencyKey("a-\(index)"), type: .expense,
                        amount: Money(unchecked: 1_000, currency: .cny), accountID: accountID,
                        occurredAt: occurredAt, source: .text
                    ))) != nil
                }
            }
            var results: [Bool] = []
            for await ok in group { results.append(ok) }
            return results
        }
        async let siriWrites: [Bool] = withTaskGroup(of: Bool.self) { group in
            for index in 0..<10 {
                group.addTask {
                    (try? await siriStore.record(LedgerRecordCommand(
                        idempotencyKey: IdempotencyKey("s-\(index)"), type: .expense,
                        amount: Money(unchecked: 1_000, currency: .cny), accountID: accountID,
                        occurredAt: occurredAt, source: .siri
                    ))) != nil
                }
            }
            var results: [Bool] = []
            for await ok in group { results.append(ok) }
            return results
        }
        let (appResults, siriResults) = try await (appWrites, siriWrites)

        let all = try await appStore.fetchTransactions()
        XCTAssertEqual(appResults.filter { $0 }.count, 10, "App 侧 10 笔都该写成功")
        XCTAssertEqual(siriResults.filter { $0 }.count, 10, "Siri 侧 10 笔都该写成功")
        XCTAssertEqual(all.count, 20, "两个实例的并发写都要留住（实测 \(all.count) 笔）")
        let state = try FinancialStateEngine.replay(
            accounts: try await appStore.fetchAccounts(),
            events: try await appStore.fetchEvents(),
            ledgerVersion: try await appStore.currentLedgerVersion()
        )
        XCTAssertEqual(state.balance(of: account.id)?.minorUnits, -20_000, "余额要反映全部 20 笔")
    }
}
