import Foundation
import StoreKit
import YuzhangProduct

/// StoreKit 2 实现。
///
/// 说明（2026-10-13 更新）：本机账号是**付费 Apple Developer Program**
/// （证书 `O=Kerry Chu, OU=XC9LAN9MW9`），所以这条真实通道**可以联调**了——
/// 但仍需两步外部动作：
///   1. 在 App Store Connect 创建 bundle id `com.yuzhang.app` 与本文件列出的商品；
///   2. Xcode 登录 Apple ID（或提供 ASC API Key）——否则上传到 TestFlight 与沙盒购买
///      都拿不到账号上下文（实测报 `exportArchive Failed to Use Accounts`）。
/// 在此之前：
///   · 门控策略、付费墙内容、购买/恢复/宽限期的**行为**由 `EntitlementTests` 用 Mock 覆盖；
///   · 这里只负责把 StoreKit 的事件翻译成 `Entitlement`，逻辑尽量薄，便于日后核对；
///   · 未配置商品时返回空列表，付费墙会如实显示"暂时没有可订阅的商品"而不是假装能买。
final class StoreKitSubscriptionStore: SubscriptionPort, @unchecked Sendable {
    private let productIDs: [String]
    private let yearlyID = "com.yuzhang.pro.yearly"
    private let monthlyID = "com.yuzhang.pro.monthly"
    /// 买断（非消耗型）。`expirationDate` 为 nil → UI 显示「已购买」而不是有效期。
    private let lifetimeID = "com.yuzhang.pro.lifetime"

    init(productIDs: [String] = [
        "com.yuzhang.pro.yearly", "com.yuzhang.pro.monthly", "com.yuzhang.pro.lifetime",
    ]) {
        self.productIDs = productIDs
    }

    /// 带失败信息的加载：**把"取商品失败"与"没有商品"分开**。
    ///
    /// 此前两者都返回空数组，于是付费墙把一次临时网络失败说成
    /// "暂时没有可订阅的商品"——用户不会想到可以重试，直接流失。
    func loadProducts() async -> SubscriptionProductsResult {
        do {
            let loaded = try await Product.products(for: productIDs)
            return .loaded(sorted(loaded))
        } catch {
            return .failed("没连上 App Store（\(error.localizedDescription)）。检查网络后重试。")
        }
    }

    func products() async -> [SubscriptionProduct] {
        await loadProducts().products
    }

    private func sorted(_ loaded: [Product]) -> [SubscriptionProduct] {
        // 排序刻意如此：年付在前（单价更低，是诚实推荐的省法），买断次之，月付最后。
        let order = [yearlyID: 0, lifetimeID: 1, monthlyID: 2]
        return loaded
            .sorted { (order[$0.id] ?? 9) < (order[$1.id] ?? 9) }
            .map { product in
                SubscriptionProduct(
                    id: product.id,
                    displayName: product.displayName,
                    // 价格与周期一律用 StoreKit 给本地化字符串，**不自己拼**
                    displayPrice: product.displayPrice,
                    periodDescription: product.type == .nonConsumable
                        ? "买断"
                        : Self.periodText(product.subscription?.subscriptionPeriod)
                )
            }
    }

    private static func periodText(_ period: Product.SubscriptionPeriod?) -> String {
        guard let period else { return "" }
        let unit: String
        switch period.unit {
        case .day: unit = "天"
        case .week: unit = "周"
        case .month: unit = "个月"
        case .year: unit = "年"
        @unknown default: unit = ""
        }
        return period.value == 1 ? "每\(unit)" : "每 \(period.value) \(unit)"
    }

    func currentEntitlement() async -> Entitlement {
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result,
                  productIDs.contains(transaction.productID) else { continue }
            // 已撤销/已过期的订阅不算（系统会在撤销后仍返回一段时间）
            if transaction.revocationDate != nil { continue }
            if let expiry = transaction.expirationDate, expiry < Date() { continue }
            return .pro(expiresAt: transaction.expirationDate, isInGracePeriod: false)
        }
        return .free
    }

    func purchase(productID: String) async throws -> Entitlement {
        guard let product = try? await Product.products(for: [productID]).first else {
            throw SubscriptionError.unavailable
        }
        let result: Product.PurchaseResult
        do {
            result = try await product.purchase()
        } catch {
            throw SubscriptionError.failed(String(describing: error))
        }
        switch result {
        case .success(let verification):
            guard case .verified(let transaction) = verification else {
                throw SubscriptionError.failed("交易未通过校验")
            }
            await transaction.finish()
            return .pro(expiresAt: transaction.expirationDate, isInGracePeriod: false)
        case .pending:
            // 待家长批准等：明确视为未完成，绝不放行
            throw SubscriptionError.pending
        case .userCancelled:
            throw SubscriptionError.cancelled
        @unknown default:
            throw SubscriptionError.failed("未知的购买结果")
        }
    }

    func restore() async throws -> Entitlement {
        do {
            try await AppStore.sync()
        } catch {
            throw SubscriptionError.failed(String(describing: error))
        }
        return await currentEntitlement()
    }
}
