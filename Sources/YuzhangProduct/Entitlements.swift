import Foundation
import os

// 订阅与权益（v0）。
//
// 设计原则（与产品哲学一致：复杂留给自己，简单留给用户）：
//   1. **核心记账永久免费**——记账、账本、预算、目标、重复记账、本地分析、导出与备份。
//      把"记一笔账"锁在付费墙后面对一个记账 App 来说是自杀，也不符合"数据是你自己的"。
//   2. 付费买的是**深度与算力**：AI 解释（要花钱调用模型）、高级分析（归因/异常/预测）。
//   3. **门控策略只有一处**（`FeatureGate`）：哪些功能需要订阅、付费墙上怎么写，
//      都由同一张表决定并由测试校验两者一致——避免"墙上一套、代码一套"。
//   4. 没有服务端校验：订阅状态来自 StoreKit，本地只做缓存；离线时按上次已知状态放行
//      （宁可让付过费的人多用几天，也不要把人挡在门外）。

/// 需要订阅才能用的功能。
public enum ProFeature: String, CaseIterable, Sendable {
    /// 云端 AI 解释与 Agentic 问答。
    ///
    /// ⚠️ **文案纪律**：这里**不能**写成"我们替你付模型费用"——实际上：
    ///   · 用户填的是**他自己的** API Key，调用费由他直接付给模型厂商；
    ///   · 端侧（Apple Foundation Models）路径是系统能力，开发者零成本；
    ///   · 本项目没有服务器，开发者侧边际成本≈0。
    /// 所以 Pro 卖的是**深度与省心**（高级预测、异常检测、把编排与证据链跑通），
    /// 不是"算力"。写成"算力费"既不诚实、也会在用户发现"AI 花的还是我自己的钱"时反噬。
    case cloudAI
    /// 高级分析：异常日检测、30/90 天趋势预测。
    case advancedAnalysis
    /// 小票的 LLM 判读（在 OCR 之上的语义纠错）。
    case receiptAI

    /// 付费墙上的一句话说明（与门控表同源）。
    public var displayName: String {
        switch self {
        case .cloudAI: return "AI 问答与解释"
        case .advancedAnalysis: return "高级分析与预测"
        case .receiptAI: return "小票智能判读"
        }
    }

    public var detail: String {
        switch self {
        case .cloudAI:
            return "用你自己的 API Key 接入模型，把数字讲成人话；理解开放式问题（「为什么这个月这么紧」）。"
                + "Key 是你自己的，我们不接触你的账目。"
        case .advancedAnalysis:
            // 文案必须与**实际门控的位置**一致：代码里锁的是异常检测与预测这两块。
            // 支出归因属于"看自己的数据"，保持免费——写在付费墙上就是虚假宣传。
            return "异常日检测（哪一天明显超了）、30/90 天趋势预测。"
        case .receiptAI:
            return "OCR 读花的小票，由模型结合上下文纠错——金额仍必须能在票面逐字找到。"
        }
    }
}

/// 权益状态。
public enum Entitlement: Sendable, Equatable {
    case free
    case pro(expiresAt: Date?, isInGracePeriod: Bool)

    public var isPro: Bool {
        if case .pro = self { return true }
        return false
    }

    /// 到期时间的展示文案（永久/试用/续订中）。
    public var renewalDescription: String? {
        guard case .pro(let expiresAt, let grace) = self else { return nil }
        if grace { return "订阅宽限期（系统正在尝试续订）" }
        guard let expiresAt else { return "已购买" }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日"
        return "有效期至 \(formatter.string(from: expiresAt))"
    }
}

/// 商品（付费墙上展示用）。
public struct SubscriptionProduct: Sendable, Equatable {
    public let id: String
    public let displayName: String
    public let displayPrice: String        // 由 StoreKit 本地化后给出，禁自己拼价格
    public let periodDescription: String

    public init(id: String, displayName: String, displayPrice: String, periodDescription: String) {
        self.id = id
        self.displayName = displayName
        self.displayPrice = displayPrice
        self.periodDescription = periodDescription
    }
}

public enum SubscriptionError: Error, Equatable {
    case unavailable        // 没有可售商品（未配置/未登录/网络不可用）
    case cancelled          // 用户取消
    case pending            // 待家长批准等
    case failed(String)
}

/// 商品列表的加载结果。
///
/// ## 为什么要区分"失败"与"没商品"
///
/// 此前两者都返回**空数组**。后果很具体：一次临时网络失败，
/// 付费墙会说"暂时没有可订阅的商品（可能是还没配置或未登录 App Store）"——
/// 用户不会想到"可以重试"，直接流失。而这两种情况的**行动指引完全不同**：
///   · 没商品 = 真的没什么可买（或未配置）；
///   · 失败   = 网络/商店暂时不可用，**值得重试**。
public enum SubscriptionProductsResult: Sendable {
    case loaded([SubscriptionProduct])
    case failed(String)

    public var products: [SubscriptionProduct] {
        if case .loaded(let items) = self { return items }
        return []
    }

    public var failureMessage: String? {
        if case .failed(let message) = self { return message }
        return nil
    }
}

/// 一条交易的**判定事实**（与 StoreKit 的 `Transaction` 解耦，便于逐条验证）。
public struct EntitlementFacts: Sendable, Equatable {
    public let productID: String
    /// 退款/撤销时间（非 nil = 已撤销，不再放行）。
    public let revokedAt: Date?
    /// 到期时间（nil = 买断，不续期）。
    public let expiresAt: Date?

    public init(productID: String, revokedAt: Date? = nil, expiresAt: Date? = nil) {
        self.productID = productID
        self.revokedAt = revokedAt
        self.expiresAt = expiresAt
    }
}

/// **权益判定的纯逻辑**：给定"当前有效交易"的判定事实，返回应该给什么权益。
///
/// 为什么单独抽出来：这段语义此前写在 StoreKit 适配器里，而它恰恰是最容易错、
/// 又最贵的一类判断——
///   · 退款后仍然放行 = 白送 Pro；
///   · 扣费重试期间不放行 = 付了钱却用不了（一星 + 退款）。
/// 抽成纯函数后，不依赖 StoreKit、不依赖设备，可以逐条钉住（见 `EntitlementResolverTests`）。
///
/// 规则（与 Apple 语义一致）：
///   1. **已撤销**（`revokedAt != nil`）→ 不给；
///   2. 有到期日且已过期，但**仍出现在"当前权益"里** → 视为**宽限期/扣费重试**，放行并如实标注；
///   3. 未过期 → 放行，带上到期日；
///   4. 无到期日（买断）→ 放行，到期日为 nil。
public enum EntitlementResolver {
    public enum Grant: Equatable, Sendable {
        case none
        case pro(expiresAt: Date?, isInGracePeriod: Bool)
    }

    public static func grant(
        for facts: [EntitlementFacts],
        productIDs: Set<String>,
        now: Date = Date()
    ) -> Grant {
        for fact in facts {
            guard productIDs.contains(fact.productID) else { continue }
            if fact.revokedAt != nil { continue }
            guard let expiresAt = fact.expiresAt else {
                return .pro(expiresAt: nil, isInGracePeriod: false)   // 买断
            }
            if expiresAt < now {
                // 仍出现在 currentEntitlements 里 = 系统在重试扣款，按宽限期放行
                return .pro(expiresAt: expiresAt, isInGracePeriod: true)
            }
            return .pro(expiresAt: expiresAt, isInGracePeriod: false)
        }
        return .none
    }
}

/// 订阅通道抽象：生产用 StoreKit 2（App 层实现），测试与预览用 Mock。
public protocol SubscriptionPort: Sendable {
    func products() async -> [SubscriptionProduct]

    /// 带失败信息的加载（**默认实现**把 `products()` 视为成功）。
    ///
    /// 给默认实现是为了不打断既有 Mock——它们只关心"有哪些商品"。
    /// 真实通道（StoreKit）**应覆盖它**，因为只有那里知道失败与空列表的区别。
    func loadProducts() async -> SubscriptionProductsResult
    func currentEntitlement() async -> Entitlement
    func purchase(productID: String) async throws -> Entitlement
    func restore() async throws -> Entitlement
}

extension SubscriptionPort {
    public func loadProducts() async -> SubscriptionProductsResult {
        .loaded(await products())
    }
}

/// 门控策略——**唯一一处**决定"什么功能需要订阅"。
public enum FeatureGate {
    /// 该功能是否需要订阅。
    public static func requiresSubscription(_ feature: ProFeature) -> Bool {
        // 当前策略：三项都属于"深度与算力"，都需要订阅。
        // 若将来决定把某一项免费（例如为了口碑），**只改这里**。
        true
    }

    public static func allows(_ feature: ProFeature, entitlement: Entitlement) -> Bool {
        !requiresSubscription(feature) || entitlement.isPro
    }

    /// 付费墙上要列出的功能（与 requiresSubscription 同源，测试会校验一致）。
    public static var paywallFeatures: [ProFeature] {
        ProFeature.allCases.filter { requiresSubscription($0) }
    }

    /// 免费版包含什么（付费墙上的"免费也有"清单，避免用户以为记账要付费）。
    public static let freeHighlights = [
        "记账：语音、文字、小票拍照",
        "账本、分类、账户、预算、目标",
        "重复记账（订阅 / 房贷 / 房租）",
        "本地分析（收支、趋势、构成）",
        "导出 CSV / 完整备份与恢复",
        "账目只存本机，默认离线（联网功能可选，逐项开关）",
    ]
}

/// 测试与预览用：内存订阅通道。
public final class MockSubscriptionStore: SubscriptionPort, @unchecked Sendable {
    private struct State {
        var entitlement: Entitlement
        var products: [SubscriptionProduct]
        var purchaseError: SubscriptionError?
    }

    // 用 OSAllocatedUnfairLock（作用域锁）而不是 NSLock：
    // NSLock 的 lock/unlock 在 async 上下文里不可用，而这些都是 async 方法。
    private let state: OSAllocatedUnfairLock<State>

    public init(
        entitlement: Entitlement = .free,
        products: [SubscriptionProduct] = [
            SubscriptionProduct(id: "com.yuzhang.pro.yearly", displayName: "语账 Pro 年付",
                                displayPrice: "¥68.00", periodDescription: "每年"),
            SubscriptionProduct(id: "com.yuzhang.pro.lifetime", displayName: "语账 Pro 买断",
                                displayPrice: "¥168.00", periodDescription: "买断"),
            SubscriptionProduct(id: "com.yuzhang.pro.monthly", displayName: "语账 Pro 月付",
                                displayPrice: "¥12.00", periodDescription: "每月"),
        ]
    ) {
        self.state = OSAllocatedUnfairLock(initialState: State(
            entitlement: entitlement, products: products, purchaseError: nil
        ))
    }

    /// 让测试构造"购买失败"。
    public func setPurchaseError(_ error: SubscriptionError?) {
        state.withLock { $0.purchaseError = error }
    }

    public func setEntitlement(_ value: Entitlement) {
        state.withLock { $0.entitlement = value }
    }

    public func products() async -> [SubscriptionProduct] {
        state.withLock { $0.products }
    }

    public func loadProducts() async -> SubscriptionProductsResult {
        .loaded(state.withLock { $0.products })
    }

    public func currentEntitlement() async -> Entitlement {
        state.withLock { $0.entitlement }
    }

    public func purchase(productID: String) async throws -> Entitlement {
        try state.withLock { current in
            if let purchaseError = current.purchaseError { throw purchaseError }
            guard current.products.contains(where: { $0.id == productID }) else {
                throw SubscriptionError.unavailable
            }
            let expires = Calendar.current.date(byAdding: .year, value: 1, to: Date())
            current.entitlement = .pro(expiresAt: expires, isInGracePeriod: false)
            return current.entitlement
        }
    }

    public func restore() async throws -> Entitlement {
        try state.withLock { current in
            if let purchaseError = current.purchaseError { throw purchaseError }
            return current.entitlement
        }
    }
}
