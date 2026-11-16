import XCTest
import Foundation
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// S2：候选构建器的**确定性来源**（学习映射批量分类 / 用户明确指令建目标）。
final class ActionCandidateBuilderTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func expense(
        merchant: MerchantID?, category: CategoryID? = nil, type: TransactionType = .expense
    ) -> Transaction {
        Transaction(
            accountID: AccountID(), type: type,
            amount: Money(unchecked: 3_000, currency: .cny),
            occurredAt: ref, merchantID: merchant, categoryID: category, source: .text
        )
    }

    // MARK: - 学习映射 → 批量分类候选

    func testLearnedMappingsProduceBatchCandidateForTwoTransactions() throws {
        let merchant = MerchantID()
        let coffee = CategoryRecord(name: "测试咖啡", kind: .expense)
        let candidate = try XCTUnwrap(ActionCandidateBuilder.batchCategorizeFromLearnedMappings(
            transactions: [expense(merchant: merchant), expense(merchant: merchant)],
            merchantNames: [merchant: "瑞幸咖啡"],
            learnedMappings: [(merchant: "瑞幸咖啡", category: "测试咖啡")],
            categories: [coffee]
        ))
        XCTAssertEqual(candidate.capability, .categorizeBatch)
        XCTAssertTrue(candidate.payloadJSON.contains(coffee.id.rawValue.uuidString))
        XCTAssertTrue(candidate.evidence.contains { $0.label.contains("学会") },
                      "证据必须说明'为什么归到这个分类'：\(candidate.evidence.map(\.label))")
    }

    /// 单笔不值得一张决策卡；没学过的商户不猜；已分类的不在候选范围。
    func testLearnedMappingsRejectInsufficientOrUnknownInputs() {
        let merchant = MerchantID()
        let coffee = CategoryRecord(name: "测试咖啡", kind: .expense)
        let one = [expense(merchant: merchant)]
        XCTAssertNil(ActionCandidateBuilder.batchCategorizeFromLearnedMappings(
            transactions: one, merchantNames: [merchant: "瑞幸咖啡"],
            learnedMappings: [(merchant: "瑞幸咖啡", category: "测试咖啡")], categories: [coffee]
        ), "单笔不提议")

        let twoUnknown = [expense(merchant: merchant), expense(merchant: merchant)]
        XCTAssertNil(ActionCandidateBuilder.batchCategorizeFromLearnedMappings(
            transactions: twoUnknown, merchantNames: [merchant: "没学过的店"],
            learnedMappings: [(merchant: "瑞幸咖啡", category: "测试咖啡")], categories: [coffee]
        ), "没学过的商户不猜")

        let knownCategory = CategoryID()
        let alreadyCategorized = [
            expense(merchant: merchant, category: knownCategory),
            expense(merchant: merchant, category: knownCategory),
        ]
        XCTAssertNil(ActionCandidateBuilder.batchCategorizeFromLearnedMappings(
            transactions: alreadyCategorized, merchantNames: [merchant: "瑞幸咖啡"],
            learnedMappings: [(merchant: "瑞幸咖啡", category: "测试咖啡")], categories: [coffee]
        ), "已分类的不在候选范围（只处理未分类）")

        // 收入交易不参与"归到支出分类"
        let incomes = [expense(merchant: merchant, type: .income), expense(merchant: merchant, type: .income)]
        XCTAssertNil(ActionCandidateBuilder.batchCategorizeFromLearnedMappings(
            transactions: incomes, merchantNames: [merchant: "瑞幸咖啡"],
            learnedMappings: [(merchant: "瑞幸咖啡", category: "测试咖啡")], categories: [coffee]
        ))
    }

    // MARK: - 用户明确指令建目标

    func testExplicitGoalCandidateWorksWithoutSurplusRequirement() throws {
        let candidate = try XCTUnwrap(ActionCandidateBuilder.goalCreateExplicit(
            name: "旅行基金", targetMinor: 500_000, currency: .cny,
            requestText: "存 5000 旅行基金", at: ref
        ))
        XCTAssertEqual(candidate.capability, .goalCreate)
        XCTAssertTrue(candidate.evidence.contains { $0.id == "user-request" },
                      "证据必须是用户原话（可追溯）")
        // 明确指令不需要"有结余"才能执行（那是主动建议的闸门）
        XCTAssertNotNil(candidate.payloadJSON.range(of: "旅行基金"))
    }

    func testExplicitGoalRejectsInvalidInputs() {
        XCTAssertNil(ActionCandidateBuilder.goalCreateExplicit(
            name: "  ", targetMinor: 100_000, currency: .cny, requestText: "x", at: ref
        ))
        XCTAssertNil(ActionCandidateBuilder.goalCreateExplicit(
            name: "目标", targetMinor: 0, currency: .cny, requestText: "x", at: ref
        ))
    }

    /// 120 秒桶内重复说 → 同一幂等键（防双击）；跨桶 → 新键（用户真想再建一个）。
    func testExplicitGoalIdempotencyUsesTimeBucket() throws {
        let first = try XCTUnwrap(ActionCandidateBuilder.goalCreateExplicit(
            name: "旅行基金", targetMinor: 500_000, currency: .cny,
            requestText: "存 5000 旅行基金", at: ref
        ))
        let sameBucket = try XCTUnwrap(ActionCandidateBuilder.goalCreateExplicit(
            name: "旅行基金", targetMinor: 500_000, currency: .cny,
            requestText: "存 5000 旅行基金", at: ref.addingTimeInterval(30)
        ))
        let nextBucket = try XCTUnwrap(ActionCandidateBuilder.goalCreateExplicit(
            name: "旅行基金", targetMinor: 500_000, currency: .cny,
            requestText: "存 5000 旅行基金", at: ref.addingTimeInterval(200)
        ))
        XCTAssertEqual(first.idempotencyKey, sameBucket.idempotencyKey)
        XCTAssertNotEqual(first.idempotencyKey, nextBucket.idempotencyKey)
    }
}
