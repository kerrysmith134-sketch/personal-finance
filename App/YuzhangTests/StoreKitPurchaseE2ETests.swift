import XCTest
import StoreKit
import StoreKitTest
@testable import yuzhang

/// StoreKit 购买链路的**端到端**验证（挂在 App 上跑，`TEST_HOST` 提供 StoreKit 上下文）。
///
/// ## 为什么必须挂在 App 上
///
/// 同一套断言放进 SwiftPM 的独立测试 bundle 会失败，而且失败得很像"商品配错了"：
/// `SKTestSession` 能加载配置，但 `Product.products(for:)` 返回空——
/// 因为 StoreKit 需要**被测 App 作为宿主**才知道"这些商品属于哪个 App"。
/// 这条边界记在 docs/29 §7，别再花一次时间重查。
///
/// ## 它验证什么（纯逻辑测试覆盖不到的接口层）
///
/// 1. 三个商品 ID 真能从 `.storekit` 解析出来；
/// 2. 买一笔后 `currentEntitlement()` 真的变 Pro；
/// 3. 退款后真的掉回 free（否则就是"白送 Pro"）；
/// 4. 买断没有到期日；
/// 5. 换一个新实例（≈换设备/重装）点"恢复购买"能拿回权益。
final class StoreKitPurchaseE2ETests: XCTestCase {
    private var session: SKTestSession!

    private let monthly = "com.yuzhang.pro.monthly"
    private let yearly = "com.yuzhang.pro.yearly"
    private let lifetime = "com.yuzhang.pro.lifetime"

    override func setUpWithError() throws {
        try super.setUpWithError()
        // 配置随**测试 bundle** 分发（project.yml 把 App/Products.storekit 拷进来），
        // 与 App 用的是同一个文件，不会漂移。
        session = try SKTestSession(configurationFileNamed: "Products")
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
    }

    override func tearDownWithError() throws {
        session?.clearTransactions()
        session = nil
        try super.tearDownWithError()
    }

    func testAllThreeProductsResolve() async {
        let store = StoreKitSubscriptionStore()
        let result = await store.loadProducts()
        XCTAssertEqual(Set(result.products.map(\.id)), [monthly, yearly, lifetime],
                       "商品没解析全：\(result.products.map(\.id))（检查 Products.storekit 与代码是否一致）")
    }

    func testPurchaseMonthlyGrantsPro() async throws {
        let store = StoreKitSubscriptionStore()
        var entitlement = await store.currentEntitlement()
        XCTAssertEqual(entitlement, .free, "干净状态下不该有 Pro")

        _ = try await session.buyProduct(identifier: monthly)

        entitlement = await store.currentEntitlement()
        XCTAssertTrue(entitlement.isPro, "买完还是 free —— 权益没有随交易生效")
        XCTAssertNotNil(entitlement.renewalDescription, "Pro 应该有可展示的到期说明")
    }

    func testRefundRevokesEntitlement() async throws {
        let store = StoreKitSubscriptionStore()
        let transaction = try await session.buyProduct(identifier: yearly)
        var entitlement = await store.currentEntitlement()
        XCTAssertTrue(entitlement.isPro)

        // 退款/撤销 —— "白送 Pro" 最容易发生的地方
        try session.refundTransaction(identifier: UInt(transaction.id))

        entitlement = await store.currentEntitlement()
        XCTAssertFalse(entitlement.isPro, "退款后仍然放行 = 白送 Pro")
    }

    func testLifetimePurchaseIsNonExpiring() async throws {
        let store = StoreKitSubscriptionStore()
        _ = try await session.buyProduct(identifier: lifetime)
        let entitlement = await store.currentEntitlement()
        XCTAssertTrue(entitlement.isPro)
        guard case .pro(let expiresAt, let grace) = entitlement else {
            return XCTFail("买断后应是 pro")
        }
        XCTAssertNil(expiresAt, "买断没有到期日（UI 靠这一点显示「已购买」而不是有效期）")
        XCTAssertFalse(grace)
    }

    func testRestoreAfterFreshStoreInstanceSeesPurchase() async throws {
        _ = try await session.buyProduct(identifier: monthly)
        // 新实例 = 模拟"换了一台设备/重装后点恢复购买"
        let store = StoreKitSubscriptionStore()
        let restored = try await store.restore()
        XCTAssertTrue(restored.isPro, "恢复购买没拿到权益")
    }
}
