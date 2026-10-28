import XCTest
import Foundation
@testable import YuzhangProduct

/// 小组件 7 天趋势（scheme v2）：同日覆盖、只留 7 天、降级不进趋势、旧快照可解码。
final class WidgetSnapshotTrendTests: XCTestCase {
    private let calendar = Calendar(identifier: .gregorian)
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func snapshot(trend: [WidgetSnapshot.TrendPoint]? = nil) -> WidgetSnapshot {
        WidgetSnapshot(
            safeToSpendText: "¥1,000", monthSpentText: "¥2,000",
            monthProgressPercent: 50, healthText: "净值 ¥10,000",
            updatedAt: ref, budgetAlert: nil,
            dataCompleteness: "complete", safeToSpendIsApproximate: false,
            ledgerVersion: 7, ledgerGeneration: 0, safeToSpendTrend: trend
        )
    }

    private func point(daysAgo: Int, text: String = "¥1,000") -> WidgetSnapshot.TrendPoint {
        WidgetSnapshot.TrendPoint(
            day: calendar.startOfDay(for: ref.addingTimeInterval(-Double(daysAgo) * 86_400)),
            text: text, approximate: false
        )
    }

    func testSameDayReplacesInsteadOfDuplicating() {
        let first = snapshot().appendingTrendPoint(point(daysAgo: 0, text: "¥800"), calendar: calendar)
        let second = first.appendingTrendPoint(point(daysAgo: 0, text: "¥900"), calendar: calendar)
        XCTAssertEqual(second.safeToSpendTrend?.count, 1, "同一天只能有一个点")
        XCTAssertEqual(second.safeToSpendTrend?.first?.text, "¥900", "后写覆盖先写")
    }

    func testKeepsOnlyLastSevenDaysAscending() {
        var snap = snapshot()
        for daysAgo in stride(from: 10, through: 0, by: -1) {
            snap = snap.appendingTrendPoint(point(daysAgo: daysAgo), calendar: calendar)
        }
        let trend = snap.safeToSpendTrend ?? []
        XCTAssertEqual(trend.count, 7, "最多 7 个点")
        XCTAssertEqual(trend, trend.sorted { $0.day < $1.day }, "按日期升序")
        // 最早的 3 个（10、9、8 天前）应被挤掉
        XCTAssertFalse(trend.contains { calendar.isDate($0.day, inSameDayAs: point(daysAgo: 10).day) })
    }

    func testDegradedSnapshotHasNoTrend() {
        let degraded = WidgetSnapshot.degraded(ledgerVersion: 1, ledgerGeneration: 0, updatedAt: ref)
        XCTAssertNil(degraded.safeToSpendTrend, "降级快照不带趋势（避免把旧趋势当现状）")
        XCTAssertEqual(degraded.safeToSpendText, "—")
    }

    func testReplacingTrendPreservesOtherFields() {
        let original = snapshot()
        let replaced = original.replacingTrend([point(daysAgo: 1)])
        XCTAssertEqual(replaced.safeToSpendText, original.safeToSpendText)
        XCTAssertEqual(replaced.ledgerVersion, original.ledgerVersion)
        XCTAssertEqual(replaced.safeToSpendTrend?.count, 1)
    }

    /// 旧快照（无 trend 字段）必须能解码，而不是整份读不出来。
    func testOldSnapshotWithoutTrendStillDecodes() throws {
        let json = """
        {"safeToSpendText":"¥1","monthSpentText":"¥2","monthProgressPercent":10,
         "healthText":"ok","updatedAt":760000000.0,"schemaVersion":1}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = try decoder.decode(WidgetSnapshot.self, from: Data(json.utf8))
        XCTAssertNil(decoded.safeToSpendTrend)
        XCTAssertEqual(decoded.safeToSpendText, "¥1")
    }

    func testRoundTripsTrendThroughJSON() throws {
        let snap = snapshot().appendingTrendPoint(point(daysAgo: 0), calendar: calendar)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let decoded = try decoder.decode(WidgetSnapshot.self, from: encoder.encode(snap))
        XCTAssertEqual(decoded.safeToSpendTrend, snap.safeToSpendTrend)
        XCTAssertEqual(decoded.schemaVersion, 2)
    }
}

/// 趋势的 VoiceOver 描述（纯逻辑，可测）。
final class WidgetTrendSummaryTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_760_000_000)

    private func points(_ texts: [String]) -> [WidgetSnapshot.TrendPoint] {
        texts.enumerated().map { index, text in
            WidgetSnapshot.TrendPoint(
                day: base.addingTimeInterval(Double(index) * 86_400),
                text: text, approximate: false
            )
        }
    }

    func testRisingFallingAndFlat() {
        XCTAssertEqual(
            WidgetSnapshot.trendSummary(points(["¥1,000", "¥1,500"])),
            "最近 2 天可放心花在上升"
        )
        XCTAssertEqual(
            WidgetSnapshot.trendSummary(points(["¥2,000", "¥1,000"])),
            "最近 2 天可放心花在下降"
        )
        XCTAssertEqual(
            WidgetSnapshot.trendSummary(points(["¥1,000", "¥1,010"])),
            "最近 2 天可放心花基本持平"
        )
    }

    func testNotEnoughPointsMeansNoSummary() {
        XCTAssertNil(WidgetSnapshot.trendSummary(nil))
        XCTAssertNil(WidgetSnapshot.trendSummary([]))
        XCTAssertNil(WidgetSnapshot.trendSummary(points(["¥1,000"])))
    }
}
