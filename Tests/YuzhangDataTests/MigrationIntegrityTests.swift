import XCTest
@testable import YuzhangData

/// P1-1：迁移框架的错误分类与后置条件。
///
/// 审计 B-10：`applyAddColumn` 曾把**任何**错误 + 列已存在 → 当成"这条迁移已生效过"并补版本戳。
/// 于是一条多语句迁移（015 = 建表 + 加列 + 建索引）如果在建表/建索引阶段失败，
/// 只要列恰好存在，就会被标成"已迁移"——**schema 半残，版本号却是对的**。
/// 这类错误比错误本身更难查：它把"没跑"伪装成"跑过了"。
final class MigrationIntegrityTests: XCTestCase {
    func testDuplicateColumnClassifierOnlyAcceptsDuplicateColumn() {
        XCTAssertTrue(Migrations.isDuplicateColumnFailure(
            DatabaseError.executionFailed(sql: "ALTER", message: "duplicate column name: beneficiary_tag_id")
        ))
        XCTAssertFalse(Migrations.isDuplicateColumnFailure(
            DatabaseError.executionFailed(sql: "CREATE", message: "no such table: beneficiary_tags")
        ))
        XCTAssertFalse(Migrations.isDuplicateColumnFailure(
            DatabaseError.executionFailed(sql: "CREATE", message: "disk I/O error")
        ))
        XCTAssertFalse(Migrations.isDuplicateColumnFailure(
            DatabaseError.openFailed("unable to open database file")
        ))
    }

    func testLatestSchemaHasAllObjectsFromEveryAddColumnMigration() async throws {
        let store = try LedgerStore(inMemory: true)

        // 015：建表 + 加列 + 建索引（三条语句必须**全部**生效）
        let tables = try await store.rowsForTesting(
            "SELECT 1 AS v FROM sqlite_master WHERE type = 'table' AND name = ?",
            [.text("beneficiary_tags")]
        )
        XCTAssertEqual(tables.count, 1, "015 的建表语句必须生效")

        let columns = try await store.rowsForTesting(
            "SELECT 1 AS v FROM pragma_table_info(?) WHERE name = ?",
            [.text("transactions"), .text("beneficiary_tag_id")]
        )
        XCTAssertEqual(columns.count, 1, "015 的加列语句必须生效")

        let indexes = try await store.rowsForTesting(
            "SELECT 1 AS v FROM sqlite_master WHERE type = 'index' AND name = ?",
            [.text("idx_transactions_beneficiary")]
        )
        XCTAssertEqual(indexes.count, 1, "015 的建索引语句必须生效")

        // 017 / 018 的加列
        let modality = try await store.rowsForTesting(
            "SELECT 1 AS v FROM pragma_table_info(?) WHERE name = ?",
            [.text("learning_applications"), .text("measured_modality")]
        )
        XCTAssertEqual(modality.count, 1)
        let recurringBeneficiary = try await store.rowsForTesting(
            "SELECT 1 AS v FROM pragma_table_info(?) WHERE name = ?",
            [.text("recurring_plans"), .text("beneficiary_tag_id")]
        )
        XCTAssertEqual(recurringBeneficiary.count, 1)
    }

    /// 版本号与 schema 必须同时到位（Fail Closed 的前提）。
    func testVersionMatchesLatestAndSchemaIsUsable() async throws {
        let store = try LedgerStore(inMemory: true)
        let version = try await store.currentLedgerVersion()
        XCTAssertGreaterThanOrEqual(version, 0)
        let userVersion = try await store.rowsForTesting("PRAGMA user_version")
        XCTAssertEqual(userVersion.first?["user_version"]?.int, Migrations.latestVersion)
        // schema 可用 = 一次真实写入能成功
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
    }
}
