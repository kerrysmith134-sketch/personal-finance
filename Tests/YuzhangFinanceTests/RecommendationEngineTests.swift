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
