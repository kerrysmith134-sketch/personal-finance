import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 方案式建议（Recommendation Agent 产品面，docs/33 V4）：
/// 从洞察（"外卖多了 ¥420"）升级为"想省 ¥500，三个选项 + 推荐影响最小的"。
/// 全部确定性引擎算出，LLM 只负责措辞（INV-02）。
final class RecommendationEngineTests: XCTestCase {
    private func slice(_ name: String, total: Int64, count: Int) -> SpendingSlice {
        SpendingSlice(categoryName: name, totalMinor: total, count: count)
    }

    func testGeneratesUpToThreeOptionsSortedByDisruption() {
        let spending = [
            slice("外卖", total: 1_200_00, count: 12),
            slice("咖啡饮品", total: 620_00, count: 10),
            slice("娱乐", total: 380_00, count: 6),
        ]
        let options = RecommendationEngine.reductionOptions(
            categorySpending: spending, targetSavingMinor: 50_000
        )
        // **凑够目标即止**：外卖砍 4 次（400）+ 咖啡砍 3 次（300）= 700 ≥ 500，
        // 不再生成第三个方案——给太多选项等于让用户重新做决策。
        XCTAssertEqual(options.count, 2, "实际：\(options.map(\.title))")
        let scores = options.map(\.disruptionScore)
        XCTAssertEqual(scores, scores.sorted(), "影响分升序（最容易坚持的在前）：\(scores)")
        XCTAssertEqual(options.first?.categoryName, "咖啡饮品", "影响最小的在前")
        XCTAssertEqual(options.first?.reduceCount, 3)
        XCTAssertEqual(options.last?.categoryName, "外卖", "影响大的在后")
        XCTAssertEqual(options.last?.estimatedSavingMinor, 40_000)
        let total = options.reduce(0) { $0 + $1.estimatedSavingMinor }
        XCTAssertGreaterThanOrEqual(total, 50_000, "方案合计要能凑够目标节省额：\(total)")
    }

    func testProtectedCategoriesAreNeverOptions() {
        let spending = [
            slice("住房", total: 550_000, count: 3),
            slice("医疗", total: 300_00, count: 4),
            slice("外卖", total: 900_00, count: 9),
        ]
        let options = RecommendationEngine.reductionOptions(
            categorySpending: spending, targetSavingMinor: 20_000
        )
        XCTAssertFalse(options.contains { ["住房", "医疗"].contains($0.categoryName) },
                       "砍房租/医疗不是选项：\(options.map(\.title))")
        XCTAssertTrue(options.allSatisfy { $0.categoryName == "外卖" })
    }

    func testFewTransactionCategoriesAreExcluded() {
        // 1-2 笔的大额不是"习惯"，是事件——不该被建议"少买 X 次"
        let spending = [
            slice("数码", total: 129_000, count: 1),
            slice("外卖", total: 450_00, count: 6),
        ]
        let options = RecommendationEngine.reductionOptions(
            categorySpending: spending, targetSavingMinor: 30_000
        )
        XCTAssertFalse(options.contains { $0.categoryName == "数码" })
    }

    func testRecommendedIsLeastDisruptive() {
        let options = [
            ReductionOption(id: "a", title: "A", categoryName: "外卖", reduceCount: 5,
                            estimatedSavingMinor: 50_000, disruptionScore: 5),
            ReductionOption(id: "b", title: "B", categoryName: "咖啡饮品", reduceCount: 2,
                            estimatedSavingMinor: 30_000, disruptionScore: 2),
        ]
        XCTAssertEqual(RecommendationEngine.recommended(options)?.id, "b",
                       "推荐影响最小的，不是省得最多的")
        XCTAssertNil(RecommendationEngine.recommended([]))
    }

    func testNoTargetNoOptions() {
        XCTAssertTrue(RecommendationEngine.reductionOptions(
            categorySpending: [slice("外卖", total: 900_00, count: 9)], targetSavingMinor: 0
        ).isEmpty)
    }
}

// MARK: V5 验证半边：订阅停止扣款 → 已验证节省

import YuzhangData

final class VerifiedSavingsTests: XCTestCase {
    private var directory: String!
    private var store: LedgerStore!

    override func setUpWithError() throws {
        directory = NSTemporaryDirectory() + "yz-vsav-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        path = directory + "/led.sqlite"
        store = try LedgerStore(path: path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(atPath: directory)
    }

    private var path: String!

    /// 造一笔指定商户/日期/金额的订阅式支出。
    private func recordSubscription(merchantID: MerchantID, minor: Int64, at date: Date) async throws {
        let command = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("sub-\(UUID().uuidString)"),
            type: .expense, amount: Money(unchecked: minor, currency: .cny),
            accountID: try await ensureCash(),
            occurredAt: date, merchantID: merchantID, source: .text
        )
        _ = try await store.record(command)
    }

    private func ensureCash() async throws -> AccountID {
        let existing = try await store.fetchAccounts()
        if let cash = existing.first { return cash.id }
        return try await store.createAccount(name: "现金", type: .cash, currency: .cny).id
    }

    /// 静默判定：nextExpectedAt + 宽限期已过且没有同商户近额新交易 → 已验证节省。
    func testSilentCancellationCountsAsVerifiedSaving() {
        let merchant = MerchantID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let monthly = RecurringSeries(
            merchantID: merchant, kind: .subscription, medianAmountMinor: 600,
            currency: .cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: now.addingTimeInterval(-40 * 86_400),
            nextExpectedAt: now.addingTimeInterval(-10 * 86_400)
        )
        // 没有任何后续交易 → 静默取消
        let savings = RecurringEngine.verifiedSavings(
            series: [monthly], transactions: [], now: now
        )
        XCTAssertEqual(savings.count, 1)
        XCTAssertEqual(savings.first?.annualMinor, 7_300, "600/月 × 12 ≈ 7300/年")
        XCTAssertEqual(savings.first?.kind, .subscription)
    }

    /// 还在续订（同商户、金额 ±25% 内的新交易）→ 不算节省。
    func testStillActiveSubscriptionIsNotCounted() {
        let merchant = MerchantID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let last = now.addingTimeInterval(-40 * 86_400)
        let series = RecurringSeries(
            merchantID: merchant, kind: .subscription, medianAmountMinor: 600,
            currency: .cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: last, nextExpectedAt: now.addingTimeInterval(-10 * 86_400)
        )
        let renewal = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 600, currency: .cny),
            occurredAt: now.addingTimeInterval(-5 * 86_400),
            merchantID: merchant, source: .text
        )
        XCTAssertNil(RecurringEngine.verifiedSavings(
            series: [series], transactions: [renewal], now: now
        ).first, "金额接近的新交易 = 还在续订")
    }

    /// 宽限期内（nextExpectedAt + grace 未到）不算——扣款可能只是延迟。
    func testWithinGracePeriodIsNotCounted() {
        let merchant = MerchantID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let series = RecurringSeries(
            merchantID: merchant, kind: .recurringBill, medianAmountMinor: 5_500,
            currency: .cny, intervalDays: 30, occurrences: 5,
            lastOccurredAt: now.addingTimeInterval(-8 * 86_400),
            nextExpectedAt: now.addingTimeInterval(-5 * 86_400)
        )
        XCTAssertNil(RecurringEngine.verifiedSavings(
            series: [series], transactions: [], now: now
        ).first, "宽限期 10 天内不该判定")
    }

    /// 换了套餐（新交易金额偏离中位数 ±25% 以上）也按静默算——保守方向的误报是少报。
    func testPlanChangeStillCountsAsSilent() {
        let merchant = MerchantID()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let series = RecurringSeries(
            merchantID: merchant, kind: .subscription, medianAmountMinor: 600,
            currency: .cny, intervalDays: 30, occurrences: 3,
            lastOccurredAt: now.addingTimeInterval(-40 * 86_400),
            nextExpectedAt: now.addingTimeInterval(-10 * 86_400)
        )
        let upgrade = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 2_500, currency: .cny),
            occurredAt: now.addingTimeInterval(-5 * 86_400),
            merchantID: merchant, source: .text
        )
        XCTAssertEqual(RecurringEngine.verifiedSavings(
            series: [series], transactions: [upgrade], now: now
        ).count, 1, "金额彻底变了但形态消失——保守判定为静默（少报好过多报）")
    }
}
