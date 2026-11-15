import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// S1 第 2 步：**执行信封的持久化与审计**（docs/37 §二、§七）。
///
/// 关注三件事：
/// 1. 信封只能经状态机迁移（非法迁移不能落库）；
/// 2. 每次迁移必须有审计行（缺一行 = 事后查不出"谁在什么时候做的"）；
/// 3. 幂等键：同一个提议重复提交不产生第二个信封。
final class ActionEnvelopeStoreTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> LedgerStore {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        return store
    }

    private func makeEnvelope(
        capability: ActionCapability = .budgetAdjust,
        idempotencyKey: String = "budget-dining-2026-11",
        at: Date? = nil
    ) throws -> ActionEnvelope {
        try ActionEnvelope.propose(
            capability: capability,
            intent: "把餐饮预算调到 ¥1,500",
            evidence: [EvidenceRef(kind: .fact, id: "budget-fact", label: "近 3 个月餐饮均超支")],
            impact: ActionImpact(affectedCount: 1, amountMinorDelta: 30_000, summary: "餐饮预算 +¥300"),
            previewText: "把餐饮预算从 ¥1,200 调到 ¥1,500",
            autonomyLevel: "confirm",
            payloadJSON: "{\"categoryID\":\"c\",\"monthlyMinor\":150000}",
            idempotencyKey: idempotencyKey,
            at: at ?? now
        )
    }

    // MARK: - 写入与幂等

    func testProposePersistsEnvelopeWithAudit() async throws {
        let store = try await makeStore()
        let envelope = try makeEnvelope()
        let (saved, isNew) = try await store.proposeAction(envelope)
        XCTAssertTrue(isNew)
        XCTAssertEqual(saved.id, envelope.id)
        XCTAssertEqual(saved.state, .proposed)

        let fetched = try await store.fetchActionEnvelope(id: envelope.id)
        XCTAssertEqual(fetched?.capability, .budgetAdjust)
        XCTAssertEqual(fetched?.payloadJSON, envelope.payloadJSON)
        XCTAssertEqual(fetched?.state, .proposed)

        let audit = try await store.fetchActionAudit(envelopeID: envelope.id)
        XCTAssertEqual(audit.map(\.event), ["proposed"], "创建也必须留审计")
        XCTAssertEqual(audit.first?.actor, "agent")
    }

    /// 同幂等键重复提交：返回**原有信封**，不新增第二行（代理重试不应双开）。
    func testProposeIsIdempotentByIdempotencyKey() async throws {
        let store = try await makeStore()
        let first = try makeEnvelope()
        let (saved, _) = try await store.proposeAction(first)

        let second = try makeEnvelope()   // 新 id，同 idempotencyKey
        let (again, isNew) = try await store.proposeAction(second)
        XCTAssertFalse(isNew)
        XCTAssertEqual(again.id, saved.id, "同键必须回到同一封信封")
        let all = try await store.fetchActionEnvelopes(limit: 10)
        XCTAssertEqual(all.count, 1)
    }

    // MARK: - 状态迁移

    func testTransitionPersistsStateAndAuditPerStep() async throws {
        let store = try await makeStore()
        let (envelope, _) = try await store.proposeAction(try makeEnvelope())

        var current = try await store.transitionActionEnvelope(
            id: envelope.id, to: .authorized, at: now.addingTimeInterval(5), actor: "user"
        )
        XCTAssertEqual(current.state, .authorized)
        XCTAssertNotNil(current.authorizedAt)

        current = try await store.transitionActionEnvelope(
            id: envelope.id, to: .executing, at: now.addingTimeInterval(6), actor: "runtime"
        )
        current = try await store.transitionActionEnvelope(
            id: envelope.id, to: .verified, at: now.addingTimeInterval(7), actor: "runtime",
            undoJSON: "{\"previousMonthlyMinor\":120000}"
        )
        XCTAssertEqual(current.state, .verified)
        XCTAssertEqual(current.undoJSON, "{\"previousMonthlyMinor\":120000}", "撤销数据要存下来（INV-22）")

        let audit = try await store.fetchActionAudit(envelopeID: envelope.id)
        XCTAssertEqual(audit.map(\.event), ["proposed", "authorized", "executing", "verified"])
        let verifiedRows = try await store.fetchActionEnvelopes(limit: 10, state: .verified)
        XCTAssertEqual(verifiedRows.count, 1)
    }

    /// 非法迁移必须抛错，并且**库里状态不能变**（不能出现"半执行"）。
    func testIllegalTransitionLeavesPersistedStateUntouched() async throws {
        let store = try await makeStore()
        let (envelope, _) = try await store.proposeAction(try makeEnvelope())

        do {
            _ = try await store.transitionActionEnvelope(
                id: envelope.id, to: .verified, at: now
            )
            XCTFail("proposed → verified 必须被拒绝")
        } catch let error as ActionEnvelopeError {
            guard case .illegalTransition = error else {
                return XCTFail("期望 illegalTransition，实际 \(error)")
            }
        }
        let fetched = try await store.fetchActionEnvelope(id: envelope.id)
        XCTAssertEqual(fetched?.state, .proposed, "非法迁移不能落库")
        let auditAfterIllegal = try await store.fetchActionAudit(envelopeID: envelope.id)
        XCTAssertEqual(auditAfterIllegal.count, 1, "也不能留审计行")
    }

    func testFailedTransitionRequiresReasonAndPersists() async throws {
        let store = try await makeStore()
        let (envelope, _) = try await store.proposeAction(try makeEnvelope())
        _ = try await store.transitionActionEnvelope(id: envelope.id, to: .authorized, at: now)
        _ = try await store.transitionActionEnvelope(id: envelope.id, to: .executing, at: now)

        do {
            _ = try await store.transitionActionEnvelope(id: envelope.id, to: .failed, at: now)
            XCTFail("failed 必须带原因")
        } catch let error as ActionEnvelopeError {
            XCTAssertEqual(error, .failureReasonRequired)
        }
        let failed = try await store.transitionActionEnvelope(
            id: envelope.id, to: .failed, at: now, failureReason: "读回校验不一致"
        )
        XCTAssertEqual(failed.state, .failed)
        XCTAssertEqual(failed.failureReason, "读回校验不一致")
        let audit = try await store.fetchActionAudit(envelopeID: envelope.id)
        XCTAssertEqual(audit.last?.event, "failed")
        XCTAssertEqual(audit.last?.detail, "读回校验不一致")
    }

    // MARK: - 过期清扫（stale authorization）

    func testExpireStaleEnvelopesOnlyTouchesOldOnes() async throws {
        let store = try await makeStore()
        let old = try makeEnvelope(idempotencyKey: "old-key", at: now.addingTimeInterval(-7_200))
        let (oldEnvelope, _) = try await store.proposeAction(old)
        _ = try await store.transitionActionEnvelope(id: oldEnvelope.id, to: .authorized, at: now.addingTimeInterval(-7_100))

        let fresh = try makeEnvelope(idempotencyKey: "fresh-key", at: now)
        let (freshEnvelope, _) = try await store.proposeAction(fresh)
        _ = try await store.transitionActionEnvelope(id: freshEnvelope.id, to: .authorized, at: now)

        let expiredCount = try await store.expireStaleActionEnvelopes(olderThan: 3_600, now: now)
        XCTAssertEqual(expiredCount, 1, "只清扫过期的授权，不能动新的")
        let oldAfter = try await store.fetchActionEnvelope(id: oldEnvelope.id)
        let freshAfter = try await store.fetchActionEnvelope(id: freshEnvelope.id)
        XCTAssertEqual(oldAfter?.state, .expired)
        XCTAssertEqual(freshAfter?.state, .authorized)
        let oldAudit = try await store.fetchActionAudit(envelopeID: oldEnvelope.id)
        XCTAssertEqual(oldAudit.last?.event, "expired")
    }
}
