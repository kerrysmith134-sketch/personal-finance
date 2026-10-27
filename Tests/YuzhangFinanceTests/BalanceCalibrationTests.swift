import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData

/// 对账（余额校准）：`adjustment` 类型 + `calibrateBalance`。
///
/// 一句话不变量：**校准改余额，绝不改进出**——否则"账对了一次，本月支出虚增一次"，
/// 用户越对账账越歪，这功能就是负资产。
final class BalanceCalibrationTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!

    override func setUpWithError() throws {
        store = try LedgerStore(inMemory: true)
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: SystemClock(), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }
    private func makeAccount(initialMinor: Int64 = 10_000) async throws -> Account {
        try await store.createAccount(name: "支付宝", type: .eWallet, currency: .cny, initialBalanceMinor: initialMinor)
    }

    private func spend(_ minor: Int64, account: AccountID) async throws {
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("spend-\(UUID().uuidString)"),
            type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            accountID: account,
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            source: .text
        ))
    }

    private func replayBalance(_ accountID: AccountID) async throws -> Int64 {
        let account = try await store.fetchAccount(accountID)
        let state = try FinancialStateEngine.replay(
            accounts: [try XCTUnwrap(account)], events: try await store.fetchEvents(), ledgerVersion: 0
        )
        return try XCTUnwrap(state.balance(of: accountID)).minorUnits
    }

    /// 上调：系统 70、实际 88 → +18 记 increase；余额到 88，**消费口径仍是那笔 30**。
    func testUpwardCalibrationFixesBalanceWithoutTouchingSpend() async throws {
        let account = try await makeAccount(initialMinor: 10_000)
        try await spend(3_000, account: account.id)
        let beforeSpend = try await replayBalance(account.id)
        XCTAssertEqual(beforeSpend, 7_000)

        let outcome = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: 8_800)
        guard case .recorded(let delta, let direction, _) = outcome else {
            return XCTFail("应当记一笔校准：\(outcome)")
        }
        XCTAssertEqual(delta, 1_800)
        XCTAssertEqual(direction, .increase)
        let after = try await replayBalance(account.id)
        XCTAssertEqual(after, 8_800, "校准后余额 = 用户声明的实际值")

        // 校准不进收支：消费口径在前后必须一致（这里没有别的账）
        let transactions = try await store.fetchTransactions()
        XCTAssertEqual(CashflowEngineSummary.expenseOnly(transactions), [3_000], "校准不能被当成一笔消费")
    }

    /// 下调：系统 70、实际 55 → decrease 15。
    func testDownwardCalibrationUsesDecreaseDirection() async throws {
        let account = try await makeAccount(initialMinor: 10_000)
        try await spend(3_000, account: account.id)
        let outcome = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: 5_500)
        guard case .recorded(let delta, let direction, _) = outcome else {
            return XCTFail("应当记一笔校准：\(outcome)")
        }
        XCTAssertEqual(delta, -1_500)
        XCTAssertEqual(direction, .decrease)
        let afterDown = try await replayBalance(account.id)
        XCTAssertEqual(afterDown, 5_500)
    }

    /// 已对平：差额为 0 是 no-op，不写账（写了就是流水噪音）。
    func testAlreadyAccurateIsANoOp() async throws {
        let account = try await makeAccount(initialMinor: 10_000)
        try await spend(3_000, account: account.id)
        let outcome = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: 7_000)
        XCTAssertEqual(outcome, .alreadyAccurate(balanceMinor: 7_000))
        let transactions = try await store.fetchTransactions()
        XCTAssertFalse(transactions.contains { $0.type == .adjustment },
                       "差额为 0 不能写校准行（前面那笔消费除外，不该有任何新增）")
        XCTAssertEqual(transactions.count, 1)
    }

    /// 非法输入：**负数**余额不是对账声明，是录入错误。
    ///
    /// 但 **0 是合法事实**（"支付宝里没钱了"），此前被 `> 0` 一并拒绝——
    /// 用户想对平到零时只能放弃。审计 B-05/B-28 指出的正是这个。
    func testNegativeExpectedBalanceIsRejectedButZeroIsLegal() async throws {
        let account = try await makeAccount(initialMinor: 5_000)
        // XCTAssertThrowsError 的 autoclosure 不支持 async：先执行再断言（项目踩过两次的坑）
        await assertThrowsAsync(try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: -5))

        // 0 应当被接受，并且余额真的变成 0
        let outcome = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: 0)
        guard case .recorded(_, let direction, _) = outcome else {
            return XCTFail("0 是合法余额声明，应当记一笔校准：\(outcome)")
        }
        XCTAssertEqual(direction, .decrease)
        let balance = try await replayBalance(account.id)
        XCTAssertEqual(balance, 0, "对平到零是用户的真实意图")
    }

    /// 领域契约：校准必须带方向、不许带对方账户（写错方向等于把余额改反）。
    func testFactoryContractForAdjustment() throws {
        let account = Account(
            id: AccountID(), name: "支付宝", type: .eWallet, currency: .cny,
            initialBalanceMinor: 0, isDefault: false, status: .active,
            createdAt: Date(), updatedAt: Date()
        )
        let missingDirection = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("k1"), type: .adjustment,
            amount: Money(unchecked: 100, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .manual
        )
        XCTAssertThrowsError(try EconomicEventFactory.makeEvent(for: missingDirection, account: account, destination: nil))

        let withDestination = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("k2"), type: .adjustment,
            amount: Money(unchecked: 100, currency: .cny), accountID: account.id,
            destinationAccountID: AccountID(), occurredAt: Date(), source: .manual,
            adjustmentDirection: .increase
        )
        XCTAssertThrowsError(try EconomicEventFactory.makeEvent(for: withDestination, account: account, destination: nil))

        let valid = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("k3"), type: .adjustment,
            amount: Money(unchecked: 100, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .manual, adjustmentDirection: .decrease
        )
        let event = try EconomicEventFactory.makeEvent(for: valid, account: account, destination: nil)
        XCTAssertEqual(event.effects.map(\.direction), [.decrease])
        XCTAssertEqual(event.type, .adjustment)
    }

    /// 老库升级：v18（type 带 CHECK）→ v19 后，旧数据原样、且能写入 adjustment。
    func testV19MigrationDropsTheTypeCheckAndPreservesData() async throws {
        let directory = NSTemporaryDirectory() + "yz-v19-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let path = directory + "/led.sqlite"

        // v19 现役库 + 一笔真实账，然后把版本压回 18（模拟老用户）
        let fresh = try LedgerStore(path: path)
        let account = try await fresh.createAccount(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 5_000)
        _ = try await fresh.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("pre-migration"),
            type: .expense, amount: Money(unchecked: 1_200, currency: .cny),
            accountID: account.id, occurredAt: Date(), source: .text
        ))
        let downgrade = try SQLiteDatabase(path: path)
        try downgrade.execute("PRAGMA user_version = 18")

        // 重开 → 升级到 v19
        let upgraded = try LedgerStore(path: path)
        let transactions = try await upgraded.fetchTransactions()
        XCTAssertEqual(transactions.count, 1, "升级不能丢数据")

        // CHECK 已去掉：直接落一行 adjustment（绕过领域层，专测 schema）
        let db = try SQLiteDatabase(path: path)
        try db.run(
            "INSERT INTO transactions (id,account_id,type,amount_minor,currency_code,occurred_at,source,created_at,updated_at) "
                + "VALUES ('11111111-1111-1111-1111-111111111111', ?, 'adjustment', 500, 'CNY', '2026-01-01T00:00:00.000Z', 'manual', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')",
            [.text(account.id.rawValue.uuidString)]
        )
        // 用**新连接**读：第二个连接的写入对持有旧读快照的连接不可见（WAL 语义）
        let freshReader = try LedgerStore(path: path)
        let after = try await freshReader.fetchTransactions()
        XCTAssertEqual(after.count, 2)
        XCTAssertTrue(after.contains { $0.type == .adjustment }, "升级后必须能写 adjustment")

        // 升级前快照（.backup-v18）按数据完整性契约生成
        XCTAssertTrue(FileManager.default.fileExists(atPath: path + ".backup-v18"))
    }
}

/// XCTAssertThrowsError 不收 async 闭包（Swift 的老限制），给一个等价物。
private func assertThrowsAsync(_ body: @autoclosure () async throws -> some Any,
                               file: StaticString = #filePath, line: UInt = #line) async {
    do { _ = try await body(); XCTFail("应当抛错", file: file, line: line) }
    catch { _ = error }
}

/// 「校准不进收支」的断言辅助：直接数 expense 笔，校准行绝不混进来。
enum CashflowEngineSummary {
    static func expenseOnly(_ transactions: [Transaction]) -> [Int64] {
        transactions.filter { $0.countsTowardTotals && $0.type == .expense }.map(\.amount.minorUnits)
    }
}

/// B-08 / B-26：校准的"读→算→写"必须绑定账本版本。
///
/// 修前：并发两次校准各自读旧余额、各写一笔 adjustment，余额被改两次。
/// 修后：`LedgerRecordCommand.expectedLedgerVersion` 在写事务内校验——
/// 期间有写入就拒绝，而不是基于过期状态算出一笔错的。
final class CalibrationConcurrencyTests: XCTestCase {
    private var store: LedgerStore!
    private var pipeline: RecordPipeline!
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(ref), timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
    }

    /// 机制：带过期版本的写入必须被拒绝，且不产生任何交易。
    func testStaleExpectedVersionIsRejected() async throws {
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000
        )
        // 先写一笔，把版本推到 1
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("v-1"), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny), accountID: account.id,
            occurredAt: ref, source: .manual
        ))
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, 1)

        do {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("v-stale"), type: .expense,
                amount: Money(unchecked: 2_000, currency: .cny), accountID: account.id,
                occurredAt: ref, source: .manual,
                expectedLedgerVersion: version - 1        // 过期的版本
            ))
            XCTFail("基于过期版本的写入必须被拒绝")
        } catch let error as LedgerError {
            guard case .concurrentModification = error else {
                return XCTFail("期望 concurrentModification，实际 \(error)")
            }
        }
        let count = try await store.fetchTransactions().count
        XCTAssertEqual(count, 1, "被拒绝的写入不能留下交易")
        let versionAfter = try await store.currentLedgerVersion()
        XCTAssertEqual(versionAfter, version, "版本不能被这次失败推进")
    }

    /// 校准正常路径：版本前置条件不影响成功（并带上当前版本）。
    func testCalibrationSucceedsWithVersionPrecondition() async throws {
        let account = try await store.createAccount(
            name: "支付宝", type: .eWallet, currency: .cny, initialBalanceMinor: 100_000
        )
        let outcome = try await pipeline.calibrateBalance(accountID: account.id, expectedMinor: 88_000)
        guard case .recorded(let delta, _, _) = outcome else {
            return XCTFail("校准应当成功：\(outcome)")
        }
        XCTAssertEqual(delta, -12_000)
    }
}
