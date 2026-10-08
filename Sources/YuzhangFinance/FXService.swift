import Foundation
import os
import YuzhangDomain
import YuzhangShared

// FX 汇率服务（P1 外部数据的第一块）：会话级缓存 + 可插拔汇率源。
// INV-14：外部汇率不自动成为金融 Truth——只用于 effectAmount 折算，写入时快照。
// 离线/源挂掉 → 返回缓存旧值（标注陈旧）；完全没有 → nil，调用方拒绝跨币种写入（Fail Closed）。

public final class CachedFXProvider: FXProvider, @unchecked Sendable {
    public struct Entry: Sendable {
        public let rate: Decimal
        public let fetchedAt: Date
    }

    public typealias RateFetcher = @Sendable (_ from: CurrencyCode, _ to: CurrencyCode) async -> Decimal?

    private let cache = OSAllocatedUnfairLock<[String: Entry]>(initialState: [:])
    private var fetcher: RateFetcher?
    private let ttl: TimeInterval
    private let clock: any YuzhangClock

    public init(ttl: TimeInterval = 12 * 3600, clock: any YuzhangClock = SystemClock()) {
        self.ttl = ttl
        self.clock = clock
    }

    /// 生产注入：真实汇率源（如 frankfurter.app / exchangerate.host，免费无 Key）。
    public func setFetcher(_ fetcher: @escaping RateFetcher) {
        self.fetcher = fetcher
    }

    /// 测试/离线预热。
    public func prime(_ rate: Decimal, from: CurrencyCode, to: CurrencyCode, at: Date? = nil) {
        cache.withLock { $0["\(from.rawValue)-\(to.rawValue)"] = Entry(rate: rate, fetchedAt: at ?? clock.now()) }
    }

    public func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal? {
        if from == to { return 1 }
        let key = "\(from.rawValue)-\(to.rawValue)"
        if let entry = cache.withLock({ $0[key] }), clock.now().timeIntervalSince(entry.fetchedAt) < ttl {
            return entry.rate
        }
        guard let fetcher else { return cache.withLock({ $0[key]?.rate }) } // 无源 → 用旧值（陈旧标注在日志）
        let fresh = await fetcher(from, to)
        guard let fresh, fresh > 0 else {
            YuzhangLog.info("汇率获取失败，回退缓存 \(key)")
            return cache.withLock({ $0[key]?.rate })
        }
        cache.withLock { $0[key] = Entry(rate: fresh, fetchedAt: clock.now()) }
        return fresh
    }
}
