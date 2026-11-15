import Foundation
import YuzhangDomain
import YuzhangShared

// 执行信封的**持久化与审计**（PRD v3 / docs/37 S1 第 2 步）。
//
// INV-21：任何代理动作都必须来自一个信封，所以信封表是"代理动过什么"的**唯一台账**；
// INV-22：撤销必须可达，所以 undo 数据随信封一起存（verified 时写入）。
//
// 审计是**每个状态迁移一行**（proposed/authorized/executing/verified/failed/expired/revoked）——
// 缺一行就等于"这一步没人知道是谁、什么时候做的"，那正是 PRD 要消灭的东西。

/// 一条动作审计（谁、何时、做了什么、结果/原因）。
public struct ActionAuditEntry: Hashable, Sendable {
    public let id: UUID
    public let envelopeID: ActionEnvelopeID
    /// 状态机事件（EnvelopeState.rawValue：proposed/authorized/…）。
    public let event: String
    /// user / agent / runtime。
    public let actor: String
    public let detail: String?
    public let createdAt: Date

    public init(id: UUID, envelopeID: ActionEnvelopeID, event: String, actor: String, detail: String?, createdAt: Date) {
        self.id = id
        self.envelopeID = envelopeID
        self.event = event
        self.actor = actor
        self.detail = detail
        self.createdAt = createdAt
    }
}

public enum ActionEnvelopeStoreError: Error, Equatable, Sendable {
    case unknownEnvelope(ActionEnvelopeID)
    /// 迁移时库里状态与内存里不一致（并发改动）→ 必须失败，不能覆盖别人的结果。
    case concurrentModification(ActionEnvelopeID)
    /// 同一个幂等键对应**不同内容**的提议 → 拒绝（与记账幂等同一纪律）。
    case idempotencyConflict(existing: ActionEnvelopeID)
    /// 库里存的 JSON 解不开（坏数据）→ 显式报错，不崩、不猜。
    case corruptedEnvelope(String)
}

extension LedgerStore {
    // MARK: - 写入

    /// 记录一个提议（proposed）。同幂等键：内容相同返回原有信封；内容不同则拒绝。
    public func proposeAction(
        _ envelope: ActionEnvelope, actor: String = "agent"
    ) async throws -> (envelope: ActionEnvelope, isNew: Bool) {
        try db.execute("BEGIN IMMEDIATE")
        do {
            if let existing = try existingEnvelopeLocked(idempotencyKey: envelope.idempotencyKey) {
                try db.execute("ROLLBACK")
                // 重试 = 同内容 → 回到同一封信封；内容变了 = 两个不同提议撞键 → 拒绝
                guard existing.capability == envelope.capability,
                      existing.payloadJSON == envelope.payloadJSON,
                      existing.intent == envelope.intent else {
                    throw ActionEnvelopeStoreError.idempotencyConflict(existing: existing.id)
                }
                return (existing, false)
            }
            try db.run("""
                INSERT INTO action_envelopes
                (id, capability, intent, evidence_json, impact_json, preview_text, autonomy_level,
                 payload_json, undo_json, state, idempotency_key, failure_reason,
                 created_at, updated_at, authorized_at, verified_at, revoked_at)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
                """, [
                    .text(envelope.id.uuidString), .text(envelope.capability.rawValue),
                    .text(envelope.intent), .text(try Self.encodeJSON(envelope.evidence)),
                    .text(try Self.encodeJSON(envelope.impact)), .text(envelope.previewText),
                    .text(envelope.autonomyLevel), .text(envelope.payloadJSON),
                    envelope.undoJSON.map { .text($0) } ?? .null,
                    .text(envelope.state.rawValue), .text(envelope.idempotencyKey),
                    envelope.failureReason.map { .text($0) } ?? .null,
                    .text(ISO8601.string(from: envelope.createdAt)),
                    .text(ISO8601.string(from: envelope.updatedAt)),
                    envelope.authorizedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                    envelope.verifiedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                    envelope.revokedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                ])
            try insertAuditLocked(
                envelopeID: envelope.id, event: envelope.state.rawValue,
                actor: actor, detail: nil, at: envelope.createdAt
            )
            try db.execute("COMMIT")
            return (envelope, true)
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    /// 迁移信封状态（唯一通道：内部走状态机校验，非法迁移抛错且不落库）。
    public func transitionActionEnvelope(
        id: ActionEnvelopeID,
        to next: EnvelopeState,
        at now: Date,
        actor: String = "runtime",
        failureReason: String? = nil,
        undoJSON: String? = nil
    ) async throws -> ActionEnvelope {
        try db.execute("BEGIN IMMEDIATE")
        do {
            guard let current = try fetchEnvelopeLocked(id: id) else {
                throw ActionEnvelopeStoreError.unknownEnvelope(id)
            }
            let updated = try ActionEnvelopeMachine.transition(
                current, to: next, at: now, failureReason: failureReason, undoJSON: undoJSON
            )
            let resolvedUndo = updated.undoJSON
            try db.run("""
                UPDATE action_envelopes
                SET state = ?, updated_at = ?, authorized_at = ?, verified_at = ?, revoked_at = ?,
                    failure_reason = ?, undo_json = ?
                WHERE id = ? AND state = ?
                """, [
                    .text(updated.state.rawValue), .text(ISO8601.string(from: updated.updatedAt)),
                    updated.authorizedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                    updated.verifiedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                    updated.revokedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                    updated.failureReason.map { .text($0) } ?? .null,
                    resolvedUndo.map { .text($0) } ?? .null,
                    .text(id.uuidString), .text(current.state.rawValue),
                ])
            guard db.changes == 1 else {
                throw ActionEnvelopeStoreError.concurrentModification(id)
            }
            try insertAuditLocked(
                envelopeID: id, event: updated.state.rawValue,
                actor: actor, detail: updated.failureReason, at: now
            )
            try db.execute("COMMIT")
            return updated
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    /// 清扫过期信封：proposed/authorized 超过 `olderThan` 秒未动 → expired（并留审计）。
    /// 返回被清扫的条数。
    @discardableResult
    public func expireStaleActionEnvelopes(
        olderThan seconds: TimeInterval, now: Date = Date()
    ) async throws -> Int {
        let cutoff = now.addingTimeInterval(-max(0, seconds))
        try db.execute("BEGIN IMMEDIATE")
        do {
            let rows = try db.rows(
                "SELECT id, state, updated_at FROM action_envelopes WHERE state IN ('proposed','authorized')"
            )
            var expired = 0
            for row in rows {
                guard let idText = row["id"]?.text, let uuid = UUID(uuidString: idText),
                      let updatedText = row["updated_at"]?.text,
                      let updatedAt = ISO8601.date(from: updatedText),
                      updatedAt < cutoff,
                      let stateText = row["state"]?.text,
                      let state = EnvelopeState(rawValue: stateText) else { continue }
                // 只有 proposed/authorized 可以过期（状态机保证）；这里再确认一次不越权
                guard ActionEnvelopeMachine.canTransition(from: state, to: .expired) else { continue }
                try db.run(
                    "UPDATE action_envelopes SET state = 'expired', updated_at = ? WHERE id = ? AND state = ?",
                    [.text(ISO8601.string(from: now)), .text(idText), .text(state.rawValue)]
                )
                guard db.changes == 1 else {
                    throw ActionEnvelopeStoreError.concurrentModification(ActionEnvelopeID(uuid))
                }
                try insertAuditLocked(
                    envelopeID: ActionEnvelopeID(uuid), event: EnvelopeState.expired.rawValue,
                    actor: "runtime", detail: "超过 \(Int(seconds)) 秒未处理，已过期", at: now
                )
                expired += 1
            }
            try db.execute("COMMIT")
            return expired
        } catch {
            try? db.execute("ROLLBACK")
            throw error
        }
    }

    // MARK: - 读取

    public func fetchActionEnvelope(id: ActionEnvelopeID) async throws -> ActionEnvelope? {
        try fetchEnvelopeLocked(id: id)
    }

    /// 最近的信封（按创建时间倒序）；可按状态过滤（审计页/决策卡用）。
    public func fetchActionEnvelopes(
        limit: Int = 50, state: EnvelopeState? = nil
    ) async throws -> [ActionEnvelope] {
        let sql: String
        let binds: [SQLiteValue]
        if let state {
            sql = "SELECT * FROM action_envelopes WHERE state = ? ORDER BY created_at DESC LIMIT ?"
            binds = [.text(state.rawValue), .int(Int64(max(1, limit)))]
        } else {
            sql = "SELECT * FROM action_envelopes ORDER BY created_at DESC LIMIT ?"
            binds = [.int(Int64(max(1, limit)))]
        }
        return try db.rows(sql, binds).compactMap { try? Self.decodeEnvelope($0) }
    }

    public func fetchActionAudit(envelopeID: ActionEnvelopeID) async throws -> [ActionAuditEntry] {
        let rows = try db.rows(
            "SELECT * FROM action_audit WHERE envelope_id = ? ORDER BY created_at, rowid",
            [.text(envelopeID.uuidString)]
        )
        return rows.compactMap { row in
            guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
                  let event = row["event"]?.text, let actor = row["actor"]?.text,
                  let createdText = row["created_at"]?.text,
                  let createdAt = ISO8601.date(from: createdText) else { return nil }
            return ActionAuditEntry(
                id: id, envelopeID: envelopeID, event: event, actor: actor,
                detail: row["detail"]?.text, createdAt: createdAt
            )
        }
    }

    // MARK: - 内部

    private func insertAuditLocked(
        envelopeID: ActionEnvelopeID, event: String, actor: String,
        detail: String?, at now: Date
    ) throws {
        try db.run(
            "INSERT INTO action_audit (id, envelope_id, event, actor, detail, created_at) VALUES (?,?,?,?,?,?)",
            [
                .text(UUID().uuidString), .text(envelopeID.uuidString), .text(event),
                .text(actor), detail.map { .text($0) } ?? .null,
                .text(ISO8601.string(from: now)),
            ]
        )
    }

    private func existingEnvelopeLocked(idempotencyKey: String) throws -> ActionEnvelope? {
        let rows = try db.rows(
            "SELECT * FROM action_envelopes WHERE idempotency_key = ? LIMIT 1",
            [.text(idempotencyKey)]
        )
        guard let row = rows.first else { return nil }
        return try Self.decodeEnvelope(row)
    }

    private func fetchEnvelopeLocked(id: ActionEnvelopeID) throws -> ActionEnvelope? {
        let rows = try db.rows(
            "SELECT * FROM action_envelopes WHERE id = ? LIMIT 1",
            [.text(id.uuidString)]
        )
        guard let row = rows.first else { return nil }
        return try Self.decodeEnvelope(row)
    }

    private static func encodeJSON<T: Encodable>(_ value: T) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ActionEnvelopeStoreError.corruptedEnvelope("编码失败")
        }
        return text
    }

    private static func decodeEnvelope(_ row: [String: SQLiteValue]) throws -> ActionEnvelope {
        func text(_ key: String) -> String? { row[key]?.text }
        func date(_ key: String) throws -> Date {
            guard let raw = text(key), let parsed = ISO8601.date(from: raw) else {
                throw ActionEnvelopeStoreError.corruptedEnvelope("时间字段 \(key) 无法解析")
            }
            return parsed
        }
        func optionalDate(_ key: String) throws -> Date? {
            guard let raw = text(key) else { return nil }
            guard let parsed = ISO8601.date(from: raw) else {
                throw ActionEnvelopeStoreError.corruptedEnvelope("时间字段 \(key) 无法解析")
            }
            return parsed
        }
        guard let idText = text("id"), let uuid = UUID(uuidString: idText),
              let capabilityText = text("capability"),
              let capability = ActionCapability(rawValue: capabilityText),
              let intent = text("intent"),
              let evidenceText = text("evidence_json"),
              let impactText = text("impact_json"),
              let stateText = text("state"),
              let state = EnvelopeState(rawValue: stateText) else {
            throw ActionEnvelopeStoreError.corruptedEnvelope("必填字段缺失或枚举非法")
        }
        let decoder = JSONDecoder()
        guard let evidence = try? decoder.decode([EvidenceRef].self, from: Data(evidenceText.utf8)),
              let impact = try? decoder.decode(ActionImpact.self, from: Data(impactText.utf8)) else {
            throw ActionEnvelopeStoreError.corruptedEnvelope("证据/影响 JSON 解不开")
        }
        return ActionEnvelope(
            id: ActionEnvelopeID(uuid),
            capability: capability,
            intent: intent,
            evidence: evidence,
            impact: impact,
            previewText: text("preview_text") ?? "",
            autonomyLevel: text("autonomy_level") ?? "",
            payloadJSON: text("payload_json") ?? "{}",
            undoJSON: text("undo_json"),
            state: state,
            idempotencyKey: text("idempotency_key") ?? "",
            failureReason: text("failure_reason"),
            createdAt: try date("created_at"),
            updatedAt: try date("updated_at"),
            authorizedAt: try optionalDate("authorized_at"),
            verifiedAt: try optionalDate("verified_at"),
            revokedAt: try optionalDate("revoked_at")
        )
    }
}
