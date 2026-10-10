import XCTest
import Foundation
@testable import YuzhangProduct

/// 订阅与门控。
///
/// 这一组测试保护两条产品红线：
///   1. **核心记账永不被锁**（免费也能完整记账、看账本、导出数据）；
///   2. **付费墙与门控策略同源**（墙上写了的才收费、收费的都在墙上写了）——
///      避免"代码锁了一处、用户完全不知道要买什么"。
final class EntitlementTests: XCTestCase {

    // MARK: - 门控策略

    /// 免费用户：核心功能全部可用，只有"深度与算力"类需要订阅。
    func testFreeTierKeepsTheCoreLoopOpen() {
        let free = Entitlement.free
        XCTAssertFalse(free.isPro)
        // 这三项是真需要订阅的
        XCTAssertFalse(FeatureGate.allows(.cloudAI, entitlement: free))
        XCTAssertFalse(FeatureGate.allows(.advancedAnalysis, entitlement: free))
        XCTAssertFalse(FeatureGate.allows(.receiptAI, entitlement: free))
        // 免费清单里必须包含"能记账、能导出"这类底线能力
        let highlights = FeatureGate.freeHighlights.joined()
        XCTAssertTrue(highlights.contains("记账"), "免费必须能记账：\(highlights)")
        XCTAssertTrue(highlights.contains("导出"), "免费必须能把数据带走：\(highlights)")
    }

    /// 付费用户：全部放开。
    func testProUnlocksEverything() {
        let pro = Entitlement.pro(expiresAt: Date().addingTimeInterval(86_400 * 30), isInGracePeriod: false)
        for feature in ProFeature.allCases {
            XCTAssertTrue(FeatureGate.allows(feature, entitlement: pro), "\(feature) 应已解锁")
        }
    }

    /// **付费墙与门控同源**：收费的功能必须都在付费墙上列出来，反之亦然。
    /// 这条不变量防止"偷偷锁了某个功能但用户不知道要买什么"。
    func testPaywallListsExactlyTheGatedFeatures() {
        let gated = ProFeature.allCases.filter { FeatureGate.requiresSubscription($0) }
        XCTAssertEqual(Set(FeatureGate.paywallFeatures), Set(gated),
                       "付费墙列出的功能与门控策略必须完全一致")
        for feature in FeatureGate.paywallFeatures {
            XCTAssertFalse(feature.displayName.isEmpty, "\(feature) 缺少付费墙标题")
            XCTAssertFalse(feature.detail.isEmpty, "\(feature) 缺少付费墙说明")
            XCTAssertGreaterThan(feature.detail.count, 10, "说明太短，用户看不懂买的是什么：\(feature)")
        }
    }

    // MARK: - 订阅通道

    func testPurchaseUpdatesEntitlement() async throws {
        let store = MockSubscriptionStore()
        let initial = await store.currentEntitlement()
        XCTAssertFalse(initial.isPro)

        let entitlement = try await store.purchase(productID: "com.yuzhang.pro.yearly")
        XCTAssertTrue(entitlement.isPro)
        let afterPurchase = await store.currentEntitlement()
        XCTAssertTrue(afterPurchase.isPro, "购买后状态应持久在通道里")
        XCTAssertNotNil(entitlement.renewalDescription)
    }

    /// 买不存在的商品 → unavailable（不能假装成功）。
    func testPurchasingUnknownProductFails() async {
        let store = MockSubscriptionStore()
        do {
            _ = try await store.purchase(productID: "not.a.product")
            XCTFail("不存在的商品不该购买成功")
        } catch let error as SubscriptionError {
            XCTAssertEqual(error, .unavailable)
        } catch {
            XCTFail("错误类型不对：\(error)")
        }
        let entitlement = await store.currentEntitlement()
        XCTAssertFalse(entitlement.isPro, "失败后不能变成付费状态")
    }

    /// 用户取消 / 待批准：都是明确失败，绝不放行。
    func testCancelledAndPendingPurchasesDoNotGrantAccess() async {
        for outcome in [SubscriptionError.cancelled, .pending] {
            let store = MockSubscriptionStore()
            store.setPurchaseError(outcome)
            do {
                _ = try await store.purchase(productID: "com.yuzhang.pro.yearly")
                XCTFail("\(outcome) 不该购买成功")
            } catch {
                XCTAssertEqual(error as? SubscriptionError, outcome)
            }
            let entitlement = await store.currentEntitlement()
            XCTAssertFalse(entitlement.isPro)
        }
    }

    /// 恢复购买：已购用户换设备后应能恢复。
    func testRestoreReturnsExistingEntitlement() async throws {
        let store = MockSubscriptionStore(entitlement: .pro(expiresAt: nil, isInGracePeriod: false))
        let restored = try await store.restore()
        XCTAssertTrue(restored.isPro)
    }

    /// 宽限期要能被识别出来（系统正在尝试续订时，用户仍应能用）。
    func testGracePeriodKeepsAccessAndIsLabelled() {
        let grace = Entitlement.pro(expiresAt: Date(), isInGracePeriod: true)
        XCTAssertTrue(grace.isPro, "宽限期内仍应可用（不把已付费的人挡在门外）")
        XCTAssertEqual(grace.renewalDescription, "订阅宽限期（系统正在尝试续订）")
        XCTAssertTrue(FeatureGate.allows(.cloudAI, entitlement: grace))
    }

    /// 价格必须来自 StoreKit 的本地化字符串，**不能自己拼**（不同地区币种不同）。
    func testPricesComeFromTheStoreNotHandWritten() async {
        let products = await MockSubscriptionStore().products()
        XCTAssertFalse(products.isEmpty)
        for product in products {
            XCTAssertFalse(product.displayPrice.isEmpty, "\(product.id) 缺少价格")
            XCTAssertFalse(product.periodDescription.isEmpty, "\(product.id) 缺少周期说明")
        }
    }
}
