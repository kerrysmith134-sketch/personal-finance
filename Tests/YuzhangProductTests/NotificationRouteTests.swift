import XCTest
@testable import YuzhangProduct

/// 通知分型深链（U3）：点通知必须落到与内容对应的页面——
/// 用户实测过"点进来什么也不是"（此前一律跳周报）。
final class NotificationRouteTests: XCTestCase {
    /// 每类干预的 episodeKey 前缀都要有明确归属（引擎 id 是稳定契约）。
    func testEngineEpisodeKeysMapToDestinations() {
        XCTAssertEqual(NotificationRoute.forEpisodeKey("budgetRunningOut:<uuid>:2026-10"), .budget)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("categorySpike:<uuid>:2026-10"), .budget)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("anomalousDay:2026-10-29"), .ledger)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("weekendPattern:2026-10"), .ledger)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("paydayPattern:2026-9-1"), .ledger)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("buffer-breach"), .ledger)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("income-gap"), .ledger)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("plan-drift-<goal-uuid>"), .ledger)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("staleReimbursement:30"), .home)
        // 首页「待报销」卡写的是裸 episodeKey "reimbursement"（非引擎的
        // staleReimbursement:<uuid>）——漏了它会误跳周报。
        XCTAssertEqual(NotificationRoute.forEpisodeKey("reimbursement"), .home)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("verifiedSaving:<uuid>:2026-10"), .profile)
        XCTAssertEqual(NotificationRoute.forEpisodeKey("sub-<merchant-uuid>"), .profile)
    }

    /// 未知前缀回周报：宁可给完整上下文，不给错地方。
    func testUnknownFallsBackToReview() {
        XCTAssertEqual(NotificationRoute.forEpisodeKey("something-new-xyz"), .review)
        XCTAssertEqual(NotificationRoute.forEpisodeKey(""), .review)
    }

    /// route 原始值必须能当 userInfo 字符串用（桥接契约）。
    func testRawValuesAreWireSafe() {
        for route in NotificationRoute.allCases {
            XCTAssertFalse(route.rawValue.isEmpty)
            XCTAssertEqual(NotificationRoute(rawValue: route.rawValue), route)
        }
    }
}
