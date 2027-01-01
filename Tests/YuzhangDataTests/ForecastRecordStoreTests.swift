import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// 审计 P1-10：预测留痕的持久化（迁移 036）。
///
/// 纪律：同一天只记第一条（不随日内刷新漂移）；回填只填一次；存量库升级必须补表。
final class ForecastRecordStoreTests: XCTestCase {
    private func makeStore() throws -> (LedgerStore, URL) {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "yz-forecast-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appending(path: "ledger.sqlite")
        return (try LedgerStore(path: url.path), dir)
    }

    private func record(id: String, madeAt: Date, horizon: Int = 30) -> ForecastRecord {
        ForecastRecord(
            id: id, madeAt: madeAt, horizonDays: horizon, currency: "CNY",
            p10Minor: 8_000, p50Minor: 10_000, p90Minor: 12_000, baselineMinor: 9_500,
            ledgerVersion: 42, inputSnapshot: "abc123", modelVersion: "montecarlo-v1",
            segment: "income:regular|density:normal|age:young"
        )
    }

    func testRoundTripIdempotentRecordAndSingleEvaluation() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let now = Date(timeIntervalSince1970: 1_770_000_000)
        let today = record(id: "2027-01-01", madeAt: now)

        let inserted = try await store.recordForecastIfAbsent(today)
        XCTAssertTrue(inserted, "第一条写入")
        var drifted = today
        drifted = ForecastRecord(
            id: today.id, madeAt: now, horizonDays: 30, currency: "CNY",
            p10Minor: 1, p50Minor: 2, p90Minor: 3, baselineMinor: nil, ledgerVersion: 43,
            inputSnapshot: "zzz", modelVersion: "montecarlo-v1", segment: nil
        )
        let overwritten = try await store.recordForecastIfAbsent(drifted)
        XCTAssertFalse(overwritten, "同日已有记录 → 不覆盖")
        let stored = try await store.fetchForecastRecords()
        XCTAssertEqual(stored.count, 1)
        XCTAssertEqual(stored[0], today, "字段逐一读回（含 segment / 账本版本）")

        let evaluated = try await store.markForecastEvaluated(id: today.id, actualMinor: 11_111, at: now)
        XCTAssertTrue(evaluated)
        let again = try await store.markForecastEvaluated(id: today.id, actualMinor: 99_999, at: now)
        XCTAssertFalse(again, "只回填一次")
        let after = try await store.fetchForecastRecords()
        XCTAssertEqual(after.first?.actualMinor, 11_111)
        XCTAssertNotNil(after.first?.evaluatedAt)
        let pending = try await store.fetchMaturedUnevaluatedForecasts(now: now.addingTimeInterval(31 * 86_400))
        XCTAssertEqual(pending, [], "已回填的不再到期")
    }

    func testMaturedQueryOnlyReturnsDueRecords() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = Date(timeIntervalSince1970: 1_770_000_000)
        _ = try await store.recordForecastIfAbsent(record(id: "a", madeAt: base.addingTimeInterval(-40 * 86_400)))
        _ = try await store.recordForecastIfAbsent(record(id: "b", madeAt: base.addingTimeInterval(-5 * 86_400)))
        let due = try await store.fetchMaturedUnevaluatedForecasts(now: base)
        XCTAssertEqual(due.map(\.id), ["a"])
    }

    /// 存量库（v35）升级：补 forecast_records 表且可用。
    func testReopeningV35DatabaseAppliesMigration036() async throws {
        let (store, dir) = try makeStore()
        defer { try? FileManager.default.removeItem(at: dir) }
        try await store.executeForTesting("DROP TABLE forecast_records")
        try await store.executeForTesting("PRAGMA user_version = 35")

        let reopened = try LedgerStore(path: dir.appending(path: "ledger.sqlite").path)
        let version = try await reopened.rowsForTesting("PRAGMA user_version").first?["user_version"]?.int
        XCTAssertEqual(version, Migrations.latestVersion)
        let tables = try await reopened.rowsForTesting(
            "SELECT 1 AS v FROM sqlite_master WHERE type='table' AND name='forecast_records'"
        )
        XCTAssertEqual(tables.count, 1, "迁移 036 必须补表")
        _ = try await reopened.recordForecastIfAbsent(record(id: "x", madeAt: Date()))
        let count = try await reopened.fetchForecastRecords().count
        XCTAssertEqual(count, 1)
    }
}
