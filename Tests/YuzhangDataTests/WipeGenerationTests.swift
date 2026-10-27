import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
import YuzhangFinance
@testable import YuzhangData

/// C-05：擦除后版本归 0，必须靠**世代号**区分"清空后的新账本"与"从未用过的账本"。
final class WipeGenerationTests: XCTestCase {
    private func makeStore() async throws -> (LedgerStore, Account) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 100_000, isDefault: true
        )
        return (store, account)
    }

    func testWipeBumpsGenerationAndResetsVersion() async throws {
        let (store, account) = try await makeStore()
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("wipe-1"), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny), accountID: account.id,
            occurredAt: Date(), source: .manual
        ))
        let generationBefore = try await store.ledgerGeneration()
        XCTAssertEqual(generationBefore, 0)

        let report = try await store.wipeAllData()
        XCTAssertEqual(report.ledgerGeneration, 1, "擦除必须推进世代")
        let generationAfter = try await store.ledgerGeneration()
        XCTAssertEqual(generationAfter, 1)
        let versionAfter = try await store.currentLedgerVersion()
        XCTAssertEqual(versionAfter, 0, "版本仍归零（重放从干净起点开始）")

        // 第二次擦除继续递增，不会因为版本已为 0 就停在 1
        let second = try await store.wipeAllData()
        XCTAssertEqual(second.ledgerGeneration, 2)
    }

    /// 一致读把世代一起读出来：快照/缓存用它判断"是否还是同一段账本"。
    func testReadSnapshotCarriesGeneration() async throws {
        let (store, _) = try await makeStore()
        _ = try await store.wipeAllData()
        let snapshot = try await store.readLedgerSnapshot()
        XCTAssertEqual(snapshot.ledgerGeneration, 1)
        XCTAssertEqual(snapshot.ledgerVersion, 0)
    }
}

/// C-05（金融层）：快照携带世代，清空前的快照不能冒充当前账本。
final class SnapshotGenerationTests: XCTestCase {
    func testSnapshotKeepsLedgerGeneration() throws {
        let account = Account(name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 1_000)
        let snapshot = try FinancialSnapshotBuilder.build(
            accounts: [account], events: [], ledgerVersion: 0, ledgerGeneration: 3
        )
        XCTAssertEqual(snapshot.ledgerGeneration, 3)
        XCTAssertEqual(snapshot.ledgerVersion, 0)
    }
}
