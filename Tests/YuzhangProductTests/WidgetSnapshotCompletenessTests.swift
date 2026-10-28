import XCTest
import Foundation
@testable import YuzhangProduct


/// C-03 / C-04：小组件快照必须能判断"是否落后于账本"与"数字是不是估算值"。
final class WidgetSnapshotVersionAndPrecisionTests: XCTestCase {
    func testSnapshotCarriesLedgerIdentityAndPrecision() {
        let snapshot = WidgetSnapshot(
            safeToSpendText: "¥1,000", monthSpentText: "¥100", monthProgressPercent: 10,
            healthText: "健康", updatedAt: Date(), budgetAlert: nil,
            dataCompleteness: "complete",
            safeToSpendIsApproximate: false,
            ledgerVersion: 42,
            ledgerGeneration: 2
        )
        XCTAssertEqual(snapshot.ledgerVersion, 42)
        XCTAssertEqual(snapshot.ledgerGeneration, 2)
        XCTAssertEqual(snapshot.safeToSpendIsApproximate, false)
        XCTAssertTrue(snapshot.isVerified)
    }

    /// 旧快照缺这些字段 → 解码为 nil（不假装知道版本/精度）。
    func testOldSnapshotDecodesWithoutVersionOrPrecision() throws {
        let json = """
        {"schemaVersion":1,"safeToSpendText":"¥100","monthSpentText":"¥10",
         "monthProgressPercent":10,"healthText":"健康","updatedAt":0}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let snapshot = try decoder.decode(WidgetSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(snapshot.ledgerVersion)
        XCTAssertNil(snapshot.ledgerGeneration)
        XCTAssertNil(snapshot.safeToSpendIsApproximate)
    }
}

/// 小组件在设置页的状态说明：必须**说清为什么不可用**，而不是只说"不可用"。
final class WidgetAvailabilitySummaryTests: XCTestCase {
    func testAvailabilitySummaryExplainsReasonWhenUnavailable() {
        let summary = WidgetSnapshotStore.availabilitySummary
        if WidgetSnapshotStore.isAvailable {
            XCTAssertTrue(summary.contains("可用"), summary)
        } else {
            XCTAssertTrue(summary.contains("不可用"), summary)
            XCTAssertTrue(summary.contains("App Groups"), "必须写出真正原因：\(summary)")
            XCTAssertTrue(summary.contains("group.app.yuzhang.shared"), "指出具体要启用的 Group：\(summary)")
        }
    }
}
