import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 性能评估（不是精确基准，只钉"量级没有爆炸"）：
/// `SpendingPace` 每次 refresh 会被调用 2~3 次（首页 + 决策 + 情景）。
/// 这里用 2 万笔交易确保单次调用在毫秒级——若哪天退化成 O(n²)，这条会先失败。
final class SpendingPacePerformanceTests: XCTestCase {
    private let reference = Date(timeIntervalSince1970: 1_760_000_000)

    private func corpus(_ count: Int) -> [Transaction] {
        (0..<count).map { index in
            Transaction(
                accountID: AccountID(), type: index % 7 == 0 ? .refund : .expense,
                amount: Money(unchecked: Int64(100 + index % 5_000), currency: .cny),
                occurredAt: reference.addingTimeInterval(-Double(index % 30) * 86_400 - 60),
                source: .manual
            )
        }
    }

    func testPaceScalesLinearlyOnLargeLedger() {
        let transactions = corpus(20_000)
        let clock = ContinuousClock()
        let elapsed = clock.measure {
            for _ in 0..<5 {
                _ = SpendingPace.dailyExpense(transactions: transactions, reference: reference, currency: .cny)
                _ = SpendingPace.dailyExpenseVolatility(transactions: transactions, reference: reference, currency: .cny)
                _ = SpendingPace.nextNDaysRoutine(transactions: transactions, reference: reference, currency: .cny)
            }
        }
        // 5 轮 × 3 个函数 × 2 万笔 ≈ 30 万次元素访问；给足余量（CI 机器慢也远低于此）。
        XCTAssertLessThan(elapsed, .milliseconds(500),
                          "SpendingPace 在 2 万笔上耗时 \(elapsed)——量级异常，可能退化成了嵌套扫描")
    }
}
