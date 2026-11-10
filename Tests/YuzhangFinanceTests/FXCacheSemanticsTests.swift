import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 第三季 R7–R8：**汇率缓存的语义**（TTL / 失败回退 / 陈旧值）。
///
/// 汇率是"外部事实"，缓存口径错了会有两种沉默后果：
/// 一是永远不刷新（用一周前的汇率折算净值），二是失败时把旧值当新值（看着正常其实过期）。
/// 这里的口径必须是：TTL 内用缓存、过期重取、取失败回退旧的（并在日志标注）、
/// 取失败且无旧值 → nil（**不猜**）。
final class FXCacheSemanticsTests: XCTestCase {
    private final class MutableClock: YuzhangClock, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date
        init(_ start: Date) { current = start }
        func now() -> Date { lock.lock(); defer { lock.unlock() }; return current }
        func advance(_ seconds: TimeInterval) {
            lock.lock(); defer { lock.unlock() }; current = current.addingTimeInterval(seconds)
        }
    }

    private final class FetchCounter: @unchecked Sendable {
        private let lock = NSLock()
        private(set) var count = 0
        private var result: Decimal?
        init(_ result: Decimal?) { self.result = result }
        func set(_ value: Decimal?) { lock.lock(); defer { lock.unlock() }; result = value }
        func next() -> Decimal? {
            lock.lock(); defer { lock.unlock() }
            count += 1
            return result
        }
    }

    private let start = Date(timeIntervalSince1970: 1_760_000_000)

    // MARK: - R7：同币种恒等 / TTL / 失败回退

    func testSameCurrencyIsIdentityWithoutFetching() async {
        let provider = CachedFXProvider()
        let counter = FetchCounter(Decimal(string: "7.15"))
        provider.setFetcher { _, _ in _ = counter.next(); return Decimal(string: "7.15") }

        let rate = await provider.rate(from: .cny, to: .cny)
        XCTAssertEqual(rate, 1)
        XCTAssertEqual(counter.count, 0, "同币种不该发请求")
    }

    func testCacheHitWithinTTLAvoidsRefetchAndExpiresAfterTTL() async {
        let clock = MutableClock(start)
        let provider = CachedFXProvider(ttl: 3_600, clock: clock)
        let counter = FetchCounter(Decimal(string: "7.15"))
        provider.setFetcher { _, _ in counter.next() }

        let first = await provider.rate(from: .usd, to: .cny)
        XCTAssertEqual(first, Decimal(string: "7.15"))
        XCTAssertEqual(counter.count, 1)

        clock.advance(3_000)                      // TTL 内
        let second = await provider.rate(from: .usd, to: .cny)
        XCTAssertEqual(second, Decimal(string: "7.15"))
        XCTAssertEqual(counter.count, 1, "TTL 内命中缓存，不该重取")

        clock.advance(1_000)                      // 过期
        let third = await provider.rate(from: .usd, to: .cny)
        XCTAssertEqual(third, Decimal(string: "7.15"))
        XCTAssertEqual(counter.count, 2, "过期后必须重取（否则一周前的汇率会一直用）")
    }

    /// 取失败：回退到缓存旧值（过期也用），但不能把失败当成功缓存。
    func testFetchFailureFallsBackToStaleValue() async {
        let clock = MutableClock(start)
        let provider = CachedFXProvider(ttl: 60, clock: clock)
        let counter = FetchCounter(Decimal(string: "7.15"))
        provider.setFetcher { _, _ in counter.next() }

        _ = await provider.rate(from: .usd, to: .cny)   // 预热
        clock.advance(120)
        counter.set(nil)                                 // 之后取失败
        let stale = await provider.rate(from: .usd, to: .cny)
        XCTAssertEqual(stale, Decimal(string: "7.15"), "取失败时回退旧值（并打日志），不是返回 nil 清空")
        XCTAssertEqual(counter.count, 2)
    }

    /// 从没成功过且取不到 → nil（**不猜**）。非法汇率（0/负）也算失败。
    func testNoCachedValueAndInvalidFetchReturnsNil() async {
        let provider = CachedFXProvider(ttl: 60, clock: MutableClock(start))
        provider.setFetcher { _, _ in nil }
        let none = await provider.rate(from: .usd, to: .cny)
        XCTAssertNil(none)

        for invalid in [Decimal(0), Decimal(-1)] {
            let provider2 = CachedFXProvider(ttl: 60, clock: MutableClock(start))
            provider2.setFetcher { _, _ in invalid }
            let value = await provider2.rate(from: .usd, to: .cny)
            XCTAssertNil(value, "非法汇率 \(invalid) 必须视为失败，不能缓存也不能返回")
        }
    }

    // MARK: - R8：没有 fetcher 时的旧值口径

    /// 没有汇率源（离线/未配置）：过期缓存仍可用（陈旧而非缺失），但没有缓存就 nil。
    func testNoFetcherUsesStaleCacheOrNil() async {
        let clock = MutableClock(start)
        let provider = CachedFXProvider(ttl: 60, clock: clock)   // 不设 fetcher
        provider.prime(Decimal(string: "7.15")!, from: .usd, to: .cny, at: start)

        clock.advance(120)
        let stale = await provider.rate(from: .usd, to: .cny)
        XCTAssertEqual(stale, Decimal(string: "7.15"), "离线时用旧值（好过没有）")

        let missing = await provider.rate(from: .jpy, to: .cny)
        XCTAssertNil(missing, "没有旧值时必须 nil，不能编一个 1")
    }

    /// 方向不通用：缓存 USD→CNY 不等于知道 CNY→USD（不自动取倒数，避免二次换算误差叠乘）。
    func testInverseDirectionIsNotDerivedFromCache() async {
        let clock = MutableClock(start)
        let provider = CachedFXProvider(ttl: 3_600, clock: clock)
        let counter = FetchCounter(Decimal(string: "7.15"))
        provider.setFetcher { _, _ in counter.next() }
        _ = await provider.rate(from: .usd, to: .cny)

        let inverse = await provider.rate(from: .cny, to: .usd)
        XCTAssertEqual(inverse, Decimal(string: "7.15"), "取的是新方向的汇率（测试源不区分方向）")
        XCTAssertEqual(counter.count, 2, "反向必须单独取，不能拿缓存值当倒数")
    }
}
