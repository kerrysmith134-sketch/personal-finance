import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 性能评估（不是精确基准，只钉"量级没有爆炸"）：
/// `SpendingPace` 每次 refresh 会被调用 2~3 次（首页 + 决策 + 情景）。
///
/// **为什么不用绝对墙钟**：这台开发机常同时跑另一个项目的模拟器 UI 测试
/// （load 200–400 是常态），绝对耗时会整体放大 2–10 倍，于是"代码没变也红"。
/// 真正要钉的是**规模增长关系**：4 倍数据 → 线性约 4 倍、退化成嵌套扫描则约 16 倍。
/// 比值对机器负载不敏感，这才是有意义的断言。
final class SpendingPacePerformanceTests: XCTestCase {
    private let reference = Date(timeIntervalSince1970: 1_760_000_000)

    private func corpus(_ count: Int) -> [Transaction] {
        // 逐项拆开写：`map` + 三元 + 嵌套算术的单表达式在旧工具链（CI 的 Swift 6.3）
        // 会报 "unable to type-check this expression in reasonable time"。
        var result: [Transaction] = []
        result.reserveCapacity(count)
        for index in 0..<count {
            let type: TransactionType = index % 7 == 0 ? .refund : .expense
            let amountMinor = Int64(100 + index % 5_000)
            let daysBack = Double(index % 30)
            let occurredAt = reference.addingTimeInterval(-daysBack * 86_400 - 60)
            result.append(Transaction(
                accountID: AccountID(), type: type,
                amount: Money(unchecked: amountMinor, currency: .cny),
                occurredAt: occurredAt, source: .manual
            ))
        }
        return result
    }

    private func seconds(_ duration: Duration) -> Double {
        let parts = duration.components
        return Double(parts.seconds) + Double(parts.attoseconds) / 1e18
    }

    private func measure(_ transactions: [Transaction], rounds: Int = 3) -> Double {
        // 预热一次：首次调用含惰性初始化开销，计入会放大小样本的耗时。
        _ = SpendingPace.dailyExpense(transactions: transactions, reference: reference, currency: .cny)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<rounds {
                _ = SpendingPace.dailyExpense(transactions: transactions, reference: reference, currency: .cny)
                _ = SpendingPace.dailyExpenseVolatility(transactions: transactions, reference: reference, currency: .cny)
                _ = SpendingPace.nextNDaysRoutine(transactions: transactions, reference: reference, currency: .cny)
            }
        }
        return seconds(elapsed)
    }

    private func ratio() -> Double {
        let small = measure(corpus(5_000))
        let large = measure(corpus(20_000))
        // 小样本可能快到计时器分辨不出（<1ms）——保底 1ms 避免除出天文数字。
        return large / max(small, 0.001)
    }

    /// 4 倍数据 → 不应超过 8 倍耗时（线性 ≈4，嵌套 ≈16）。
    /// 取两次测量里**较小**的那次：负载抖动只会让比值变大，取小更不容易误报。
    func testPaceScalesLinearlyNotQuadratically() {
        let first = ratio()
        let second = ratio()
        let best = min(first, second)
        XCTAssertLessThan(best, 8.0,
                          "SpendingPace 在 4 倍数据上耗时增长了 \(String(format: "%.1f", best)) 倍"
                              + "（线性应≈4，嵌套扫描≈16）——量级异常")
    }

    /// 冷启动兜底：即便机器很慢，2 万笔 × 3 个函数 × 3 轮也不该到秒级两位数。
    /// 这条不追求精确，只拦"完全失控"。
    func testLargeLedgerDoesNotHang() {
        let elapsed = measure(corpus(20_000))
        XCTAssertLessThan(elapsed, 30, "2 万笔一次分析超过 30 秒，已不可用")
    }
}
