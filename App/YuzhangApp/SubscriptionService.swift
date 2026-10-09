import Foundation
import StoreKit
import YuzhangShared

// 订阅骨架（StoreKit 2，docs/09 定价再校准）：
// 核心记账（含端侧 AI）永久免费；订阅只解锁「云端深度洞察」。
// 无产品配置（App Store Connect 未建商品）→ 优雅降级为未订阅，不崩溃。
// 定价实验（docs/07 §6）拍板后只需填 productID。

public enum SubscriptionTier: String, Sendable {
    case free
    case pro // 云端深度洞察/高级自动化
}

public protocol EntitlementObserving: Sendable {
    func currentTier() async -> SubscriptionTier
}

/// StoreKit 2 实现：App Store Connect 未配置商品时 currentTier() = .free。
public final class StoreKitEntitlements: EntitlementObserving {
    public static let proProductID = "com.yuzhang.pro.yearly" // 占位，定价拍板后建商品

    public init() {}

    public func currentTier() async -> SubscriptionTier {
        do {
            for await entitlement in Transaction.currentEntitlements {
                if case let .verified(transaction) = entitlement,
                   transaction.productID == Self.proProductID,
                   transaction.revocationDate == nil {
                    return .pro
                }
            }
        } catch {
            YuzhangLog.info("订阅查询失败，按免费处理: \(error)")
        }
        return .free
    }

    /// 商品加载（设置页展示价格用；未配置返回空数组）。
    public func loadProducts() async -> [Product] {
        do {
            return try await Product.products(for: [Self.proProductID])
        } catch {
            YuzhangLog.info("商品加载失败: \(error)")
            return []
        }
    }
}

/// 功能门控（INV-07：门控只影响"云端深度"能力，绝不影响记账可用性）。
public struct FeatureGate: Sendable {
    public let tier: SubscriptionTier

    public init(tier: SubscriptionTier) {
        self.tier = tier
    }

    /// 云端深度洞察（Pro）：端侧 AI 永远免费（竞品做不到的差异，docs/09 §四）
    public var cloudDeepInsightEnabled: Bool { tier == .pro }
    /// 未来：家庭协作（P2）
    public var householdEnabled: Bool { tier == .pro }
    /// 记账/账本/本地 AI —— 永久免费，任何 tier 都可用（INV-18 的商业面）
    public var coreBookkeepingEnabled: Bool { true }
}
