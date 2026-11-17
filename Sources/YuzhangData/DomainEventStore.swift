import Foundation
import YuzhangDomain

// S6：领域事件队列的 SQLite 实现（迁移 032）。actor 串行化，幂等由 dedupe_key UNIQUE 兜底。

extension LedgerStore: DomainEventQueueing {
    @discardableResult
    public func enqueueDomainEvent(_ event: DomainEvent) async throws -> Bool {
        let now = ISO8601.string(from: event.occurredAt)
        try db.run(
            """
            INSERT OR IGNORE INTO domain_events
              (id, kind, occurred_at, dedupe_key, payload, status, attempts, last_error, created_at, updated_at)
            VALUES (?,?,?,?,?,'pending',0,NULL,?,?)
            """,
            [
                .text(event.id.rawValue.uuidString), .text(event.kind.rawValue),
                .text(now), .text(event.dedupeKey), .text(event.payloadJSON), .text(now), .text(now),
            ]
        )
        // INSERT OR IGNORE：changes() = 1 表示真的插入了；0 表示 dedupe_key 已存在（幂等）
        let rows = try db.rows("SELECT changes() AS c")
        return (rows.first?["c"]?.int ?? 0) == 1
    }

    public func fetchPendingDomainEvents(
        limit: Int = 20, maxAttempts: Int = 3
    ) async throws -> [QueuedDomainEvent] {
        let rows = try db.rows(
            """
            SELECT * FROM domain_events
            WHERE status IN ('pending','failed') AND attempts < ?
            ORDER BY occurred_at ASC
            LIMIT ?
            """,
            [.int(Int64(maxAttempts)), .int(Int64(limit))]
        )
        return rows.compactMap { row in
            guard let idText = row["id"]?.text, let id = UUID(uuidString: idText),
                  let kindText = row["kind"]?.text,
                  let kind = DomainEventKind(rawValue: kindText),
                  let occurredText = row["occurred_at"]?.text,
                  let occurredAt = ISO8601.date(from: occurredText),
                  let dedupe = row["dedupe_key"]?.text,
                  let statusText = row["status"]?.text,
                  let status = DomainEventStatus(rawValue: statusText) else { return nil }
            let payload = row["payload"]?.text ?? "{}"
            let attempts = Int(row["attempts"]?.int ?? 0)
            let lastError = row["last_error"]?.text
            return QueuedDomainEvent(
                event: DomainEvent(
                    id: DomainEventID(id), kind: kind, occurredAt: occurredAt,
                    dedupeKey: dedupe, payloadJSON: payload
                ),
                status: status, attempts: attempts, lastError: lastError
            )
        }
    }

    public func markDomainEventProcessed(id: DomainEventID, at now: Date) async throws {
        try db.run(
            """
            UPDATE domain_events
            SET status = 'processed', attempts = attempts + 1, updated_at = ?
            WHERE id = ?
            """,
            [.text(ISO8601.string(from: now)), .text(id.rawValue.uuidString)]
        )
    }

    public func markDomainEventFailed(id: DomainEventID, error: String, at now: Date) async throws {
        try db.run(
            """
            UPDATE domain_events
            SET status = 'failed', attempts = attempts + 1, last_error = ?, updated_at = ?
            WHERE id = ?
            """,
            [.text(error), .text(ISO8601.string(from: now)), .text(id.rawValue.uuidString)]
        )
    }
}
