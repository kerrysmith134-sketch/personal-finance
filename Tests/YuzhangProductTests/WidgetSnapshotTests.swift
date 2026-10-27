import XCTest
import Foundation
@testable import YuzhangProduct

/// 小组件共享快照。
///
/// 小组件最怕两件事：**显示过期数字**（用户以为那就是现在的余额）、
/// **显示半截数据**（编码方式变了导致解码失败却硬渲染）。这一组把它钉住。
final class WidgetSnapshotTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yz-widget-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func snapshot(updatedAt: Date) -> WidgetSnapshot {
        WidgetSnapshot(
            safeToSpendText: "¥1,200", monthSpentText: "¥3,500",
            monthProgressPercent: 48, healthText: "净值 ¥12,000",
            updatedAt: updatedAt, budgetAlert: "「餐饮」花得偏快"
        )
    }

    // MARK: - 往返

    func testWriteThenReadRoundTrip() throws {
        let now = Date()
        XCTAssertTrue(WidgetSnapshotStore.write(snapshot(updatedAt: now), to: directory))
        let result = WidgetSnapshotStore.read(now: now, from: directory)
        guard case .fresh(let read) = result else {
            return XCTFail("应读到新鲜快照，实际 \(result)")
        }
        XCTAssertEqual(read.safeToSpendText, "¥1,200")
        XCTAssertEqual(read.monthSpentText, "¥3,500")
        XCTAssertEqual(read.budgetAlert, "「餐饮」花得偏快")
        XCTAssertEqual(read.schemaVersion, WidgetSnapshot.currentSchemaVersion)
    }

    func testMissingSnapshotIsReportedAsMissing() {
        let result = WidgetSnapshotStore.read(now: Date(), from: directory)
        XCTAssertEqual(result, .missing)
        XCTAssertTrue(result.needsRefreshHint, "没有数据时应引导用户打开 App")
    }

    // MARK: - 过期（小组件不能把旧数字当现值）

    func testStaleSnapshotIsFlaggedNotShownAsCurrent() throws {
        let now = Date()
        let old = now.addingTimeInterval(-(WidgetSnapshotStore.freshnessWindow + 60))
        _ = WidgetSnapshotStore.write(snapshot(updatedAt: old), to: directory)

        let result = WidgetSnapshotStore.read(now: now, from: directory)
        guard case .stale(let read, let age) = result else {
            return XCTFail("过期快照应标为 stale，实际 \(result)")
        }
        XCTAssertEqual(read.safeToSpendText, "¥1,200", "过期也要能读出来（用于标注，而不是当成空白）")
        XCTAssertGreaterThan(age, WidgetSnapshotStore.freshnessWindow)
        XCTAssertTrue(result.needsRefreshHint, "过期应提示同步")
    }

    /// 保鲜期边界附近仍算新鲜；但**不能断言"恰好等于"**——
    /// `.iso8601` 编码会把时间截到整秒，小数秒会让"恰好等于"偏向过期。
    /// 对 6 小时的保鲜窗口来说这点误差无所谓，但测试要按真实行为写。
    func testSnapshotNearFreshnessBoundaryIsStillFresh() throws {
        let now = Date()
        let nearBoundary = now.addingTimeInterval(-(WidgetSnapshotStore.freshnessWindow - 2))
        _ = WidgetSnapshotStore.write(snapshot(updatedAt: nearBoundary), to: directory)
        guard case .fresh = WidgetSnapshotStore.read(now: now, from: directory) else {
            return XCTFail("边界内 2 秒应仍算新鲜")
        }
    }

    /// 用户改系统时间导致"快照来自未来"时，不能永远显示为最新。
    func testFutureDatedSnapshotIsTreatedAsStale() throws {
        let now = Date()
        let future = now.addingTimeInterval(3_600)
        _ = WidgetSnapshotStore.write(snapshot(updatedAt: future), to: directory)
        guard case .stale = WidgetSnapshotStore.read(now: now, from: directory) else {
            return XCTFail("来自未来的快照应视为异常（stale），否则会永远显示为最新")
        }
    }

    // MARK: - 向前兼容（编码方式演进）

    /// 旧版本快照（没有 schemaVersion）必须仍能解码，否则用户升级后会看到空白。
    func testLegacySnapshotWithoutSchemaVersionStillDecodes() throws {
        let json = """
        {"safeToSpendText":"¥800","monthSpentText":"¥2,000","monthProgressPercent":30,
         "healthText":"数据不足","updatedAt":"2026-10-10T12:00:00Z"}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let snapshot = try decoder.decode(WidgetSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snapshot.schemaVersion, 1, "缺 schemaVersion 时按 1 处理")
        XCTAssertNil(snapshot.budgetAlert, "缺可选字段应为 nil，而不是解码失败")
    }

    /// 数据结构真的对不上时：当作"没有"（显示引导态），**不要**渲染半截数字。
    func testCorruptedSnapshotReadsAsMissing() throws {
        try Data("{ 这不是 JSON".utf8).write(to: directory.appending(path: WidgetSnapshot.fileName))
        XCTAssertEqual(WidgetSnapshotStore.read(now: Date(), from: directory), .missing)

        try Data(#"{"safeToSpendText":"¥1"}"#.utf8).write(to: directory.appending(path: WidgetSnapshot.fileName))
        XCTAssertEqual(WidgetSnapshotStore.read(now: Date(), from: directory), .missing,
                       "缺必需字段也不能硬渲染")
    }

    /// 容器不可用时写入失败要**明确返回 false**（调用方可诊断），而不是静默当作成功。
    func testWriteReportsFailureWhenContainerUnavailable() {
        let bogus = URL(fileURLWithPath: "/definitely/not/writable/yz")
        XCTAssertFalse(WidgetSnapshotStore.write(snapshot(updatedAt: Date()), to: bogus),
                       "写不进去必须返回 false")
    }
}

/// B-43：小组件快照必须携带账本完整性，旧快照按"不完整"处理。
final class WidgetSnapshotCompletenessTests: XCTestCase {
    func testCompletenessDrivesNote() {
        let complete = WidgetSnapshot(
            safeToSpendText: "¥100", monthSpentText: "¥10", monthProgressPercent: 10,
            healthText: "健康", updatedAt: Date(), budgetAlert: nil,
            dataCompleteness: "complete"
        )
        XCTAssertTrue(complete.isVerified)
        XCTAssertNil(complete.completenessNote)

        let degraded = WidgetSnapshot(
            safeToSpendText: "¥100", monthSpentText: "¥10", monthProgressPercent: 10,
            healthText: "健康", updatedAt: Date(), budgetAlert: nil,
            dataCompleteness: "degraded"
        )
        XCTAssertFalse(degraded.isVerified)
        XCTAssertEqual(degraded.completenessNote, "暂定")
    }

    /// 旧快照（没有 dataCompleteness 字段）必须能解码，并按"数据不完整"处理。
    func testOldSnapshotWithoutCompletenessDecodesAsUnknown() throws {
        let json = """
        {"schemaVersion":1,"safeToSpendText":"¥100","monthSpentText":"¥10",
         "monthProgressPercent":10,"healthText":"健康","updatedAt":0}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(WidgetSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.dataCompleteness)
        XCTAssertFalse(snapshot.isVerified)
        XCTAssertEqual(snapshot.completenessNote, "数据不完整")
    }
}
