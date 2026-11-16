import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance
@testable import YuzhangData
import YuzhangProduct

/// S2：订阅取消 → 下个周期扣款消失的**验证闭环**（PRD v3 D3）。
final class SubscriptionCancellationTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        return c
    }
    private func envelopeID() -> ActionEnvelopeID { ActionEnvelopeID() }

    private func record(
        merchantID: MerchantID, cancelledAt: Date, expectedNext: Date
    ) -> SubscriptionCancellation {
        SubscriptionCancellation(
            merchantID: merchantID, merchantName: "测试订阅",
            amountMinor: 2_500, currency: .cny, intervalDays: 30,
            cancelledAt: cancelledAt, expectedNextChargeAt: expectedNext, createdAt: cancelledAt
        )
    }

    private func transaction(
        _ merchantID: MerchantID, minor: Int64, at date: Date,
        type: TransactionType = .expense
    ) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: date, merchantID: merchantID, source: .manual
        )
    }

    // MARK: - 引擎判定

    func testAwaitingBeforeDeadline() {
        let merchant = MerchantID()
        let cancellation = record(
            merchantID: merchant,
            cancelledAt: now.addingTimeInterval(-5 * 86_400),
            expectedNext: now.addingTimeInterval(10 * 86_400)
        )
        let outcome = SubscriptionCancellationEngine.evaluate(
            cancellation, transactions: [], now: now
        )
        XCTAssertEqual(outcome.state, .awaitingVerification)
        XCTAssertNil(outcome.annualSavingMinor)
    }

    func testVerifiedWhenNoChargeAppearedAfterDeadline() {
        let merchant = MerchantID()
        let cancellation = record(
            merchantID: merchant,
            cancelledAt: now.addingTimeInterval(-40 * 86_400),
            expectedNext: now.addingTimeInterval(-20 * 86_400)
        )
        let outcome = SubscriptionCancellationEngine.evaluate(
            cancellation, transactions: [], now: now, graceDays: 7
        )
        XCTAssertEqual(outcome.state, .verified)
        // 2500 分 / 30 天 → 年化 ≈ 30417 分
        XCTAssertEqual(outcome.annualSavingMinor, 30_417)
    }

    func testChargedAgainWhenMatchingChargeAppears() {
        let merchant = MerchantID()
        let cancelledAt = now.addingTimeInterval(-40 * 86_400)
        let cancellation = record(
            merchantID: merchant, cancelledAt: cancelledAt,
            expectedNext: now.addingTimeInterval(-20 * 86_400)
        )
        let charge = transaction(
            merchant, minor: 2_500, at: cancelledAt.addingTimeInterval(30 * 86_400)
        )
        let outcome = SubscriptionCancellationEngine.evaluate(
            cancellation, transactions: [charge], now: now
        )
        XCTAssertEqual(outcome.state, .chargedAgain, "取消后又扣款 = 取消没生效")
        XCTAssertNil(outcome.annualSavingMinor)
    }

    /// 同商户的其他消费（金额差很多）不算"取消失败"——否则 Uber 打车会被当成 Uber 会员续费。
    func testUnrelatedChargeDoesNotCountAsRenewal() {
        let merchant = MerchantID()
        let cancelledAt = now.addingTimeInterval(-40 * 86_400)
        let cancellation = record(
            merchantID: merchant, cancelledAt: cancelledAt,
            expectedNext: now.addingTimeInterval(-20 * 86_400)
        )
        let unrelated = transaction(
            merchant, minor: 100, at: cancelledAt.addingTimeInterval(5 * 86_400)  // ¥1 打车
        )
        let outcome = SubscriptionCancellationEngine.evaluate(
            cancellation, transactions: [unrelated], now: now
        )
        XCTAssertEqual(outcome.state, .verified)
    }

    /// 退款/收入不是"又扣款"。
    func testRefundsAndIncomeDoNotCountAsRenewal() {
        let merchant = MerchantID()
        let cancelledAt = now.addingTimeInterval(-40 * 86_400)
        let cancellation = record(
            merchantID: merchant, cancelledAt: cancelledAt,
            expectedNext: now.addingTimeInterval(-20 * 86_400)
        )
        let refund = transaction(
            merchant, minor: 2_500, at: cancelledAt.addingTimeInterval(3 * 86_400), type: .refund
        )
        let outcome = SubscriptionCancellationEngine.evaluate(
            cancellation, transactions: [refund], now: now
        )
        XCTAssertEqual(outcome.state, .verified)
    }

    func testVerifiedAnnualSavingsSumsOnlyVerifiedRecords() {
        let a = MerchantID(), b = MerchantID()
        let verified = record(merchantID: a, cancelledAt: now.addingTimeInterval(-60 * 86_400),
                              expectedNext: now.addingTimeInterval(-40 * 86_400))
        let awaiting = record(merchantID: b, cancelledAt: now.addingTimeInterval(-2 * 86_400),
                              expectedNext: now.addingTimeInterval(28 * 86_400))
        let total = SubscriptionCancellationEngine.verifiedAnnualSavings(
            [verified, awaiting], transactions: [], now: now
        )
        XCTAssertEqual(total, 30_417, "只累计已验证的")
    }

    // MARK: - 存储 + 执行器 + 候选（端到端）

    func testStoreAndExecutorRoundTrip() async throws {
        let store = try LedgerStore(inMemory: true)
        let merchant = MerchantID()
        let cancellation = record(
            merchantID: merchant,
            cancelledAt: now.addingTimeInterval(-5 * 86_400),
            expectedNext: now.addingTimeInterval(10 * 86_400)
        )
        try await store.saveSubscriptionCancellation(cancellation)
        let fetched = try await store.fetchSubscriptionCancellations()
        XCTAssertEqual(fetched.map(\.id), [cancellation.id])

        var verified = fetched[0]
        verified = SubscriptionCancellation(
            id: verified.id, merchantID: verified.merchantID, merchantName: verified.merchantName,
            amountMinor: verified.amountMinor, currency: verified.currency,
            intervalDays: verified.intervalDays, cancelledAt: verified.cancelledAt,
            expectedNextChargeAt: verified.expectedNextChargeAt,
            state: .verified, verifiedAt: now, createdAt: verified.createdAt
        )
        try await store.updateSubscriptionCancellation(verified)
        let afterUpdate = try await store.fetchSubscriptionCancellations()
        XCTAssertEqual(afterUpdate.first?.state, .verified)

        try await store.deleteSubscriptionCancellation(id: cancellation.id)
        let afterDelete = try await store.fetchSubscriptionCancellations()
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testCandidateToEnvelopeToExecutorEndToEnd() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let merchant = MerchantID()
        let series = RecurringSeries(
            merchantID: merchant, kind: .subscription, medianAmountMinor: 2_500,
            currency: .cny, intervalDays: 30, occurrences: 6,
            lastOccurredAt: now.addingTimeInterval(-40 * 86_400),
            nextExpectedAt: now.addingTimeInterval(-10 * 86_400)
        )
        let candidate = try XCTUnwrap(ActionCandidateBuilder.subscriptionMarkCancelled(
            series: series, merchantName: "测试订阅", now: now
        ))
        let runner = ActionEnvelopeRunner(
            store: store,
            registry: ActionExecutorRegistry(executors: [
                SubscriptionMarkCancelledExecutor(cancellations: store),
            ])
        )
        let proposed = try await runner.propose(try candidate.envelope(at: now))
        _ = try await runner.authorize(id: proposed.envelope.id, at: now)
        let step = try await runner.executeAuthorized(id: proposed.envelope.id, at: now)
        XCTAssertEqual(step.envelope.state, .verified, step.envelope.failureReason ?? "")

        let saved = try await store.fetchSubscriptionCancellations()
        XCTAssertEqual(saved.count, 1)
        XCTAssertEqual(saved[0].merchantID, merchant)
        // 引擎在"无扣款"账本上判定为已验证
        let outcome = SubscriptionCancellationEngine.evaluate(saved[0], transactions: [], now: now)
        XCTAssertEqual(outcome.state, .verified)

        // 撤销：记录删除
        _ = try await runner.undo(id: proposed.envelope.id, at: now)
        let afterUndo = try await store.fetchSubscriptionCancellations()
        XCTAssertTrue(afterUndo.isEmpty)
    }
}
