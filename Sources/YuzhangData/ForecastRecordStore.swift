import Foundation
import YuzhangDomain

// 预测留痕（审计 P1-10「Forecast Backtesting」）。
//
// 每天发布的支出预测落一行；到期（madeAt + horizonDays ≤ 现在）后回填实际净支出。
// 记分卡（ForecastCalibrator.scorecard）只吃**已回填**的行——"当时发出去的数字后来兑现了没有"
// 必须是持久事实，不能每次都重新模拟。
//
// 同一自然日只记第一条（`recordIfAbsent`）：日内账本一变预测就会漂，留痕要的是"那天早上
// 用户看到的是哪个数"，不是最后一次刷新的数。

public enum ForecastRecordStoreError: Error, Equatable, Sendable {
    case corruptedRecord(id: String)
}

extension LedgerStore {
    /// 当日第一条预测（按 `record.id` 幂等）；已有同 id 的行 → 不覆盖，返回 false。
    @discardableResult
    public func recordForecastIfAbsent(_ record: ForecastRecord) async throws -> Bool {
        try db.run(
            """
            INSERT OR IGNORE INTO forecast_records
              (id, made_at, horizon_days, currency_code, p10_minor, p50_minor, p90_minor, baseline_minor,
               ledger_version, input_snapshot, model_version, segment, actual_minor, evaluated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            [
                .text(record.id),
                .text(ISO8601.string(from: record.madeAt)),
                .int(Int64(record.horizonDays)),
                .text(record.currency),
                .int(record.p10Minor), .int(record.p50Minor), .int(record.p90Minor),
                record.baselineMinor.map { .int($0) } ?? .null,
                .int(record.ledgerVersion),
                .text(record.inputSnapshot),
                .text(record.modelVersion),
                record.segment.map { .text($0) } ?? .null,
                record.actualMinor.map { .int($0) } ?? .null,
                record.evaluatedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
            ]
        )
        return db.changes > 0
    }

    /// 回填实际值（到期对账）。只更新尚未回填的行，避免把已对账的历史改掉。
    @discardableResult
    public func markForecastEvaluated(id: String, actualMinor: Int64, at date: Date) async throws -> Bool {
        try db.run(
            """
            UPDATE forecast_records
            SET actual_minor = ?, evaluated_at = ?
            WHERE id = ? AND actual_minor IS NULL
            """,
            [.int(actualMinor), .text(ISO8601.string(from: date)), .text(id)]
        )
        return db.changes > 0
    }

    /// 最近的预测记录（新 → 旧）。
    public func fetchForecastRecords(limit: Int = 120) async throws -> [ForecastRecord] {
        try db.rows("SELECT * FROM forecast_records ORDER BY made_at DESC LIMIT ?", [.int(Int64(limit))])
            .compactMap { row in Self.forecastRecord(from: row) }
    }

    /// 已到期但还没回填的记录。
    public func fetchMaturedUnevaluatedForecasts(now: Date, limit: Int = 60) async throws -> [ForecastRecord] {
        try await fetchForecastRecords(limit: 500).filter { !$0.isEvaluated && $0.isMatured(at: now) }.prefix(limit).map { $0 }
    }

    static func forecastRecord(from row: [String: SQLiteValue]) -> ForecastRecord? {
        guard let id = row["id"]?.text,
              let madeAt = row["made_at"]?.text.flatMap(ISO8601.date(from:)),
              let horizon = row["horizon_days"]?.int,
              let currency = row["currency_code"]?.text,
              let p10 = row["p10_minor"]?.int, let p50 = row["p50_minor"]?.int, let p90 = row["p90_minor"]?.int,
              let ledgerVersion = row["ledger_version"]?.int,
              let snapshot = row["input_snapshot"]?.text,
              let modelVersion = row["model_version"]?.text else { return nil }
        return ForecastRecord(
            id: id, madeAt: madeAt, horizonDays: Int(horizon), currency: currency,
            p10Minor: p10, p50Minor: p50, p90Minor: p90, baselineMinor: row["baseline_minor"]?.int,
            ledgerVersion: ledgerVersion, inputSnapshot: snapshot, modelVersion: modelVersion,
            segment: row["segment"]?.text, actualMinor: row["actual_minor"]?.int,
            evaluatedAt: row["evaluated_at"]?.text.flatMap(ISO8601.date(from:))
        )
    }
}
