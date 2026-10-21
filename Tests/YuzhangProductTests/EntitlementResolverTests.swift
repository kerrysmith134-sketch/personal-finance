import XCTest
@testable import YuzhangProduct

/// 权益判定的**纯逻辑**逐条验证。
///
/// 为什么值得单独立一组：这段语义直接对应钱——
///   · 退款后仍放行 = 白送 Pro；
///   · 扣费重试期间不放行 = 付了钱却用不了（一星 + 退款）。
/// 它不需要 StoreKit、不需要设备，所以可以在任何机器上稳定跑。
final class EntitlementResolverTests: XCTestCase {
    private let products: Set<String> = ["com.yuzhang.pro.monthly", "com.yuzhang.pro.yearly", "com.yuzhang.pro.lifetime"]
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: TimeInterval = 86_400

    func testActiveSubscriptionGrantsPro() {
        let grant = EntitlementResolver.grant(
            for: [EntitlementFacts(productID: "com.yuzhang.pro.yearly", expiresAt: now.addingTimeInterval(30 * day))],
            productIDs: products, now: now
        )
        XCTAssertEqual(grant, .pro(expiresAt: now.addingTimeInterval(30 * day), isInGracePeriod: false))
    }

    func testExpiredButStillCurrentIsGracePeriod() {
        // 过期但仍出现在 currentEntitlements = 扣费重试/宽限期：**必须放行**并如实标注
        let expiry = now.addingTimeInterval(-2 * day)
        let grant = EntitlementResolver.grant(
            for: [EntitlementFacts(productID: "com.yuzhang.pro.monthly", expiresAt: expiry)],
            productIDs: products, now: now
        )
        XCTAssertEqual(grant, .pro(expiresAt: expiry, isInGracePeriod: true))
    }

    func testRevokedIsNotGranted() {
        // 退款/撤销：即便未到期也不给
        let grant = EntitlementResolver.grant(
            for: [EntitlementFacts(
                productID: "com.yuzhang.pro.yearly",
                revokedAt: now.addingTimeInterval(-day),
                expiresAt: now.addingTimeInterval(300 * day)
            )],
            productIDs: products, now: now
        )
        XCTAssertEqual(grant, .none)
    }

    func testLifetimeHasNoExpiry() {
        let grant = EntitlementResolver.grant(
            for: [EntitlementFacts(productID: "com.yuzhang.pro.lifetime")],
            productIDs: products, now: now
        )
        XCTAssertEqual(grant, .pro(expiresAt: nil, isInGracePeriod: false))
    }

    func testUnknownProductIsIgnored() {
        // 别的 App/别的商品的交易绝不能放行（历史上真出现过"读任意交易当权益"的写法）
        let grant = EntitlementResolver.grant(
            for: [EntitlementFacts(productID: "com.someone.else.pro", expiresAt: now.addingTimeInterval(day))],
            productIDs: products, now: now
        )
        XCTAssertEqual(grant, .none)
    }

    func testRevokedOneFallsBackToTheNextValidOne() {
        // 有两条（例如订阅 + 买断）：已撤销的那条跳过，仍然给出有效的那条
        let grant = EntitlementResolver.grant(
            for: [
                EntitlementFacts(productID: "com.yuzhang.pro.monthly", revokedAt: now, expiresAt: now.addingTimeInterval(day)),
                EntitlementFacts(productID: "com.yuzhang.pro.lifetime"),
            ],
            productIDs: products, now: now
        )
        XCTAssertEqual(grant, .pro(expiresAt: nil, isInGracePeriod: false))
    }
}
