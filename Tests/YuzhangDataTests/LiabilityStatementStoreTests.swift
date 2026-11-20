import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// C12-B v3：账单留档的持久化（迁移 034）。
final class LiabilityStatementStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func statement(_ account: AccountID, month: Int, spend: Int64 = 10_000) -> LiabilityStatement {
        let start = Date(timeIntervalSince1970: 1_790_000_000 + Double(month) * 2_600_000)
        return LiabilityStatement(
            accountID: account, periodStart: start,
            periodEnd: start.addingTimeInterval(2_600_000),
            spendMinor: spend, refundsMinor: 0, paymentsMinor: 0,
            netIncreaseMinor: spend, createdAt: now
        )
    }

    func testSaveAndFetchNewestFirst() async throws {
        let store = try LedgerStore(inMemory: true)
        let account = AccountID()
        try await store.saveLiabilityStatement(statement(account, month: 1, spend: 10_000))
        try await store.saveLiabilityStatement(statement(account, month: 2, spend: 20_000))
        let fetched = try await store.fetchLiabilityStatements(accountID: account, limit: 10)
        XCTAssertEqual(fetched.count, 2)
        XCTAssertEqual(fetched[0].spendMinor, 20_000, "最新一期在前")
    }

    func testUpsertIsIdempotentForSameCycle() async throws {
        let store = try LedgerStore(inMemory: true)
        let account = AccountID()
        let first = statement(account, month: 1, spend: 10_000)
        try await store.saveLiabilityStatement(first)
        let corrected = LiabilityStatement(
            accountID: account, periodStart: first.periodStart, periodEnd: first.periodEnd,
            spendMinor: 12_000, refundsMinor: 0, paymentsMinor: 0,
            netIncreaseMinor: 12_000, createdAt: now
        )
        try await store.saveLiabilityStatement(corrected)
        let fetched = try await store.fetchLiabilityStatements(accountID: account, limit: 10)
        XCTAssertEqual(fetched.count, 1, "同账户同周期只保留一行")
        XCTAssertEqual(fetched[0].spendMinor, 12_000, "重算覆盖旧摘要")
    }

    func testWipeClearsStatements() async throws {
        let store = try LedgerStore(inMemory: true)
        let account = AccountID()
        try await store.saveLiabilityStatement(statement(account, month: 1))
        let report = try await store.wipeAllData()
        XCTAssertEqual(report.deletedRows["liability_statements"], 1)
        let after = try await store.fetchLiabilityStatements(accountID: account, limit: 10)
        XCTAssertTrue(after.isEmpty)
    }
}
