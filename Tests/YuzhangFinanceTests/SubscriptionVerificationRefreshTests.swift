import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// B3 配套：订阅验证重算抽成纯函数后，前台/后台共用同一口径（不能分叉）。
final class SubscriptionVerificationRefreshTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func record(
        merchant: MerchantID, state: SubscriptionCancellationState = .awaitingVerification
    ) -> SubscriptionCancellation {
        SubscriptionCancellation(
            merchantID: merchant, merchantName: "测试订阅", amountMinor: 2_500,
            currency: .cny, intervalDays: 30,
            cancelledAt: now.addingTimeInterval(-40 * 86_400),
            expectedNextChargeAt: now.addingTimeInterval(-10 * 86_400),
            state: state, verifiedAt: nil, chargedAgainTransactionID: nil,
            createdAt: now.addingTimeInterval(-40 * 86_400)
        )
    }

    private func charge(_ merchant: MerchantID, at offsetDays: Double) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 2_500, currency: .cny),
            occurredAt: now.addingTimeInterval(-offsetDays * 86_400),
            merchantID: merchant, source: .manual
        )
    }

    func testVerifiedWhenNoChargeAfterExpectedDate() {
        let merchant = MerchantID()
        let refresh = SubscriptionVerificationRefresh.run(
            records: [record(merchant: merchant)], transactions: [], now: now
        )
        XCTAssertEqual(refresh.updatedRecords.count, 1)
        XCTAssertEqual(refresh.updatedRecords[0].state, .verified)
        XCTAssertEqual(refresh.verifiedAnnualMinor, 30_417)
        XCTAssertTrue(refresh.chargedAgain.isEmpty)
    }

    func testChargedAgainWhenMatchingChargeAppears() {
        let merchant = MerchantID()
        let refresh = SubscriptionVerificationRefresh.run(
            records: [record(merchant: merchant)],
            transactions: [charge(merchant, at: 5)], now: now
        )
        XCTAssertEqual(refresh.updatedRecords.first?.state, .chargedAgain)
        XCTAssertEqual(refresh.chargedAgain.count, 1)
        XCTAssertEqual(refresh.verifiedAnnualMinor, 0, "取消没生效不能计入节省")
    }

    func testAlreadyVerifiedRecordsDoNotProduceUpdates() {
        let merchant = MerchantID()
        var verified = record(merchant: merchant, state: .verified)
        verified = SubscriptionCancellation(
            id: verified.id, merchantID: verified.merchantID, merchantName: verified.merchantName,
            amountMinor: verified.amountMinor, currency: verified.currency,
            intervalDays: verified.intervalDays, cancelledAt: verified.cancelledAt,
            expectedNextChargeAt: verified.expectedNextChargeAt,
            state: .verified, verifiedAt: now, chargedAgainTransactionID: nil,
            createdAt: verified.createdAt
        )
        let refresh = SubscriptionVerificationRefresh.run(
            records: [verified], transactions: [], now: now
        )
        XCTAssertTrue(refresh.updatedRecords.isEmpty, "状态没变就不写库（幂等刷新）")
        XCTAssertEqual(refresh.verifiedAnnualMinor, 30_417)
    }
}
