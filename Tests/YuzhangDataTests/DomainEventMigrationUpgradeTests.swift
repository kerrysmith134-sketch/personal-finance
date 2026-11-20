import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangData

/// B6（docs/40）：迁移 032 的**存量库升级路径**（v31 有数据 → v32 事件表可用）。
///
/// 现有测试覆盖"最新 schema 正确"与"迁移重试"，但不覆盖真实升级：
/// 把库停在 v31 且缺 `domain_events`，重新打开必须补表并可用。
final class DomainEventMigrationUpgradeTests: XCTestCase {
    func testReopeningV31DatabaseAppliesMigration032() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "yz-migration-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appending(path: "ledger.sqlite").path
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1) 先建到最新版，然后人为退回 v31 并删掉事件表（模拟存量库）
        let first = try LedgerStore(path: path)
        try await first.executeForTesting("DROP TABLE domain_events")
        try await first.executeForTesting("PRAGMA user_version = 31")
        let schemaVersionAfterDowngrade = try await first
            .rowsForTesting("PRAGMA user_version").first?["user_version"]?.int
        XCTAssertEqual(schemaVersionAfterDowngrade, 31)

        // 2) 重新打开：迁移 032 必须补表
        let reopened = try LedgerStore(path: path)
        let schemaVersion = try await reopened
            .rowsForTesting("PRAGMA user_version").first?["user_version"]?.int
        XCTAssertEqual(schemaVersion, Migrations.latestVersion, "重新打开应升级到当前最新版本")
        let tables = try await reopened.rowsForTesting(
            "SELECT 1 AS v FROM sqlite_master WHERE type='table' AND name='domain_events'"
        )
        XCTAssertEqual(tables.count, 1, "迁移 032 必须把事件表补回来")

        // 3) 表可用（幂等入队 + 待处理查询）
        let inserted = try await reopened.enqueueDomainEvent(DomainEvent(
            kind: .ledgerChanged, occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            dedupeKey: "ledger:upgrade-test"
        ))
        XCTAssertTrue(inserted)
        let pending = try await reopened.fetchPendingDomainEvents(limit: 10, maxAttempts: 3)
        XCTAssertEqual(pending.count, 1)
    }
}
