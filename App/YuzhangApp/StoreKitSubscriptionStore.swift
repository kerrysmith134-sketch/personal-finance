import Foundation
import StoreKit
import YuzhangProduct

/// StoreKit 2 实现。
///
/// 说明（诚实标注）：这条真实通道**在当前环境无法验证**——付费账号与沙盒测试者
/// 都需要付费开发者账号（本项目用的是免费 Personal Team）。
/// 因此：
///   · 门控策略、付费墙内容、购买/恢复/宽限期的**行为**都由 `EntitlementTests` 用 Mock 覆盖；
///   · 这里只负责把 StoreKit 的事件翻译成 `Entitlement`，逻辑尽量薄，便于日后核对；
///   · 未配置商品时返回空列表，付费墙会如实显示"暂时没有可订阅的商品"而不是假装能买。
final class StoreKitSubscriptionStore: SubscriptionPort, @unchecked Sendable {
    private let productIDs: [String]
    private let yearlyID = "com.yuzhang.pro.yearly"
    private let monthlyID = "com.yuzhang.pro.monthly"

    init(productIDs: [String] = ["com.yuzhang.pro.yearly", "com.yuzhang.pro.monthly"]) {
        self.productIDs = productIDs
    }

    func products() async -> [SubscriptionProduct] {
        guard let loaded = try? await Product.products(for: productIDs) else { return [] }
        // 年付在前（默认推荐更省的选择是诚实做法：年付单价更低）
        return loaded
            .sorted { $0.id == yearlyID && $1.id != yearlyID }
            .map { product in
                SubscriptionProduct(
                    id: product.id,
                    displayName: product.displayName,
                    // 价格与周期一律用 StoreKit 给本地化字符串，**不自己拼**
                    displayPrice: product.displayPrice,
                    periodDescription: Self.periodText(product.subscription?.subscriptionPeriod)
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
