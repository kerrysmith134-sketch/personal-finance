import XCTest
import StoreKit
import StoreKitTest
import YuzhangProduct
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
        //
        // **显式用 contentsOf（测试 bundle 定位）**：`configurationFileNamed:` 只在
        // 主 bundle（App）里找，而配置刻意不随 App 分发（project.yml 的 excludes）。
        // 资源缺失时必须**在这里明确失败**，否则症状是 `Product.products()` 返回空
        // ——看起来像"商品配错了"，实际是配置没加载（docs/29 §7 记过这个误导）。
        let testBundle = Bundle(for: Self.self)
        guard let configurationURL = testBundle.url(forResource: "Products", withExtension: "storekit") else {
            XCTFail("测试 bundle（\(testBundle.bundleURL.lastPathComponent)）里没有 Products.storekit")
            throw NSError(domain: "StoreKitE2E", code: 1)
        }
        session = try SKTestSession(contentsOf: configurationURL)
        session.resetToDefaultState()
        session.disableDialogs = true
        session.clearTransactions()
    }

    override func tearDownWithError() throws {
        session?.clearTransactions()
        session = nil
        try super.tearDownWithError()
    }

    /// 等到权益满足条件（最多 `timeout` 秒）。
    ///
    /// 为什么需要：StoreKit 的**状态传播是异步的**——`session.buyProduct` 返回后，
    /// `Transaction.currentEntitlements` 不保证在同一个 tick 就包含新交易（退款同理）。
    /// 这不是产品 bug：App 里 `purchase()` 直接用返回的交易给权益，`Transaction.updates`
    /// 也会推刷新；但测试若"读后立即断言"，拿到的是传播前的旧值。
    private func waitForEntitlement(
        _ store: StoreKitSubscriptionStore,
        expectsPro: Bool,
        timeout: TimeInterval = 5,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> Entitlement {
        let deadline = Date().addingTimeInterval(timeout)
        var latest = await store.currentEntitlement()
        while Date() < deadline {
            if latest.isPro == expectsPro { return latest }
            try? await Task.sleep(nanoseconds: 100_000_000)
            latest = await store.currentEntitlement()
        }
        XCTAssertEqual(latest.isPro, expectsPro,
                       "等了 \(timeout) 秒权益仍是 \(latest)（期望 isPro=\(expectsPro)）",
                       file: file, line: line)
        return latest
    }

    func testAllThreeProductsResolve() async {
        let store = StoreKitSubscriptionStore()
        let result = await store.loadProducts()
        XCTAssertEqual(Set(result.products.map(\.id)), [monthly, yearly, lifetime],
                       "商品没解析全：ids=\(result.products.map(\.id)) "
                         + "failure=\(result.failureMessage ?? "nil") "
                         + "mainBundle=\(Bundle.main.bundleURL.lastPathComponent)")
    }

    func testPurchaseMonthlyGrantsPro() async throws {
        let store = StoreKitSubscriptionStore()
        var entitlement = await store.currentEntitlement()
        XCTAssertEqual(entitlement, .free, "干净状态下不该有 Pro")

        _ = try await session.buyProduct(identifier: monthly)

        entitlement = await waitForEntitlement(store, expectsPro: true)
        XCTAssertTrue(entitlement.isPro, "买完还是 free —— 权益没有随交易生效")
        XCTAssertNotNil(entitlement.renewalDescription, "Pro 应该有可展示的到期说明")
    }

    func testRefundRevokesEntitlement() async throws {
        let store = StoreKitSubscriptionStore()
        let transaction = try await session.buyProduct(identifier: yearly)
        _ = await waitForEntitlement(store, expectsPro: true)

        // 退款/撤销 —— "白送 Pro" 最容易发生的地方
        try session.refundTransaction(identifier: UInt(transaction.id))

        // 撤销事务的传播比购买更慢（实测偶发超过 5s，尤其紧跟全量单测之后跑）。
        // 这不是放宽断言：期望值仍是 isPro == false，只是给 StoreKit 更长的时间把撤销推过来。
        let entitlement = await waitForEntitlement(store, expectsPro: false, timeout: 20)
        XCTAssertFalse(entitlement.isPro, "退款后仍然放行 = 白送 Pro")
    }

    func testLifetimePurchaseIsNonExpiring() async throws {
        let store = StoreKitSubscriptionStore()
        _ = try await session.buyProduct(identifier: lifetime)
        // 与月付同理：StoreKit 状态传播是异步的，直接读会偶发 free（实测抖动）。
        let entitlement = await waitForEntitlement(store, expectsPro: true)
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
        // 再等一次：有的系统版本里 sync 返回后权益态还会晚一拍
        _ = await waitForEntitlement(store, expectsPro: true)
    }
}
