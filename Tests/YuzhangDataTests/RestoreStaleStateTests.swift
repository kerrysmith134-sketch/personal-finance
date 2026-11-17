import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// B1（docs/40）：恢复备份语义 = 回到备份那一刻；
/// 代理动作/订阅验证结论/事件队列/派生判断都引用旧账本，必须随账本作废。
final class RestoreStaleStateTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    func testRestoreClearsAgentAndEventStateButKeepsGoals() async throws {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let baseline = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("baseline-1"), type: .expense,
            amount: Money(unchecked: 3_000, currency: .cny),
            accountID: account.id, occurredAt: now, source: .manual
        ))
        _ = baseline
        // 备份 = 现在这份账本（一笔交易）
        let snapshot = try await store.readLedgerSnapshot()

        // 备份之后产生的"代理/派生"数据
        let envelope = try ActionEnvelope.propose(
            capability: .budgetAdjust, intent: "调预算",
            evidence: [EvidenceRef(kind: .fact, id: "f", label: "证据")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 1_000, summary: "影响"),
            previewText: "调预算", autonomyLevel: "confirm",
            payloadJSON: "{}", idempotencyKey: "restore-1", at: now
        )
        _ = try await store.proposeAction(envelope, actor: "test")
        _ = try await store.enqueueDomainEvent(DomainEvent(
            kind: .ledgerChanged, occurredAt: now, dedupeKey: "ledger:99"
        ))
        try await store.saveSubscriptionCancellation(SubscriptionCancellation(
            merchantID: MerchantID(), merchantName: "测试订阅", amountMinor: 2_500,
            currency: .cny, intervalDays: 30,
            cancelledAt: now.addingTimeInterval(-40 * 86_400),
            expectedNextChargeAt: now.addingTimeInterval(-10 * 86_400),
            state: .awaitingVerification, verifiedAt: nil, chargedAgainTransactionID: nil,
            createdAt: now.addingTimeInterval(-40 * 86_400)
        ))
        let goal = try await store.createGoal(GoalDefinition(
            name: "旅行", targetMinor: 500_000, currency: .cny, deadline: nil, createdAt: now
        ))

        // 恢复同一份备份
        _ = try await store.restoreBackup(
            accounts: snapshot.accounts, transactions: snapshot.transactions,
            events: snapshot.events
        )

        // 代理/事件/订阅验证 → 作废；目标（用户数据，不在备份里）→ 保留
        let envelopes = try await store.fetchActionEnvelopes(limit: 50)
        XCTAssertTrue(envelopes.isEmpty, "恢复后旧动作信封必须作废（避免指向不存在的交易）")
        let events = try await store.fetchPendingDomainEvents(limit: 10, maxAttempts: 3)
        XCTAssertTrue(events.isEmpty, "恢复后旧事件队列必须作废（避免按旧版本消费）")
        let cancellations = try await store.fetchSubscriptionCancellations()
        XCTAssertTrue(cancellations.isEmpty, "恢复后旧订阅验证结论必须作废")
        let goals = try await store.fetchGoals()
        XCTAssertEqual(goals.map { $0.id }, [goal.id], "用户目标不是账本事实，恢复不应删")
        // 账本仍是一笔交易
        let txs = try await store.fetchTransactions()
        XCTAssertEqual(txs.count, 1)
    }
}
