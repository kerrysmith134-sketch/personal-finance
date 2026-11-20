import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// C12-B：负债条款的持久化（迁移 033）+ 清空覆盖。
final class LiabilityStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_795_000_000)

    private func terms(_ kind: LiabilityKind = .creditCard) -> LiabilityTerms {
        LiabilityTerms(
            accountID: AccountID(), kind: kind,
            creditLimitMinor: 1_000_000, aprBps: 1824,
            statementDay: 5, dueDay: 25,
            minimumPaymentBps: 1000, minimumPaymentMinor: 10_000,
            originalPrincipalMinor: 5_000_000, monthlyInstallmentMinor: 200_000,
            annualFeeMinor: 1_800, originationFeeMinor: 3_000,
            createdAt: now
        )
    }

    func testSaveAndFetchRoundtrip() async throws {
        let store = try LedgerStore(inMemory: true)
        let item = terms()
        try await store.saveLiabilityTerms(item)
        let fetched = try await store.fetchLiabilityTerms()
        XCTAssertEqual(fetched.count, 1)
        XCTAssertEqual(fetched[0], item)
        let byAccount = try await store.fetchLiabilityTerms(accountID: item.accountID)
        XCTAssertEqual(byAccount, item)
    }

    func testSaveReplacesExistingTerms() async throws {
        let store = try LedgerStore(inMemory: true)
        var item = terms()
        try await store.saveLiabilityTerms(item)
        item = LiabilityTerms(
            accountID: item.accountID, kind: .consumerLoan, creditLimitMinor: nil,
            aprBps: 600, statementDay: nil, dueDay: nil,
            minimumPaymentBps: nil, minimumPaymentMinor: nil,
            originalPrincipalMinor: 2_000_000, monthlyInstallmentMinor: 100_000,
            createdAt: now
        )
        try await store.saveLiabilityTerms(item)
        let fetched = try await store.fetchLiabilityTerms()
        XCTAssertEqual(fetched.count, 1, "同账户只保留最新条款")
        XCTAssertEqual(fetched[0].kind, .consumerLoan)
    }

    func testDelete() async throws {
        let store = try LedgerStore(inMemory: true)
        let item = terms()
        try await store.saveLiabilityTerms(item)
        try await store.deleteLiabilityTerms(accountID: item.accountID)
        let fetched = try await store.fetchLiabilityTerms()
        XCTAssertTrue(fetched.isEmpty)
    }

    func testWipeClearsLiabilityTerms() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.saveLiabilityTerms(terms())
        let report = try await store.wipeAllData()
        XCTAssertEqual(report.deletedRows["liability_accounts"], 1)
        let fetched = try await store.fetchLiabilityTerms()
        XCTAssertTrue(fetched.isEmpty)
    }
}
