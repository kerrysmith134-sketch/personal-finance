import XCTest
import Foundation
import YuzhangFinance
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// 第三季 R17–R20：**标签与拆分在编辑/冲销/删除后的往返**。
final class TagRelationRoundTripTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        return (store, account.id)
    }

    // MARK: - R17：删分类时，拆分并入「其他」且不破坏合计（含已存在「其他」一份的情况）

    func testDeletingCategoryMergesSplitsIntoExistingFallbackShare() async throws {
        let (store, account) = try await makeStore()
        let doomed = try await store.createCategory(name: "测试即将删除", kind: .expense)
        let fallbackRow = try await store.findCategory(named: CategoryFallback.name)
        let fallback = try XCTUnwrap(fallbackRow)

        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("split-merge-1"), type: .expense,
            amount: Money(unchecked: 10_000, currency: .cny),
            accountID: account, occurredAt: ref, categoryID: doomed.id, source: .manual
        ))
        try await store.saveCategorySplits(transactionID: tx.id, splits: [
            CategorySplit(categoryID: doomed.id, amountMinor: 6_000),
            CategorySplit(categoryID: fallback.id, amountMinor: 4_000),
        ])
        _ = try await store.deleteCategory(doomed.id)

        let splits = try await store.fetchCategorySplits(transactionID: tx.id)
        let fallbackShare = splits.first { $0.categoryID == fallback.id }?.amountMinor
        XCTAssertEqual(fallbackShare, 10_000, "两份「其他」必须合并（6,000 + 4,000），不能丢一份")
        XCTAssertEqual(splits.count, 1)
        XCTAssertEqual(splits.reduce(0) { $0 + $1.amountMinor }, 10_000, "合计仍等于交易金额")
    }

    // MARK: - R18：删分类后合计仍可用（splits 至少不会让账本写不进去）

    func testCategoryDeletionReportCountsMovedTransactions() async throws {
        let (store, account) = try await makeStore()
        let doomed = try await store.createCategory(name: "测试搬家", kind: .expense)
        let fallbackRow = try await store.findCategory(named: CategoryFallback.name)
        let fallback = try XCTUnwrap(fallbackRow)
        for index in 0..<3 {
            _ = try await store.record(LedgerRecordCommand(
                idempotencyKey: IdempotencyKey("move-\(index)"), type: .expense,
                amount: Money(unchecked: 1_000, currency: .cny),
                accountID: account, occurredAt: ref, categoryID: doomed.id, source: .manual
            ))
        }
        let report = try await store.deleteCategory(doomed.id)
        XCTAssertEqual(report.transactionsMoved, 3, "报告要如实说搬了几笔（界面据此告知用户）")
        let moved = try await store.fetchTransactions().filter { $0.categoryID == fallback.id }
        XCTAssertEqual(moved.count, 3)
    }

    // MARK: - R19：编辑交易时标签跟着走

    func testAmendPreservesBeneficiaryTag() async throws {
        let (store, account) = try await makeStore()
        let tag = try await store.ensureBeneficiaryTag(named: "测试女儿")
        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("tag-amend-1"), type: .expense,
            amount: Money(unchecked: 5_000, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
        try await store.setBeneficiary(transactionID: tx.id, tagID: tag.id)

        let amended = try await store.amend(
            transactionID: tx.id,
            to: TransactionAmendment(
                type: .expense, amountMinor: 6_000, currency: .cny,
                accountID: account, occurredAt: ref, note: "金额更正"
            ),
            reason: "更正"
        )
        XCTAssertEqual(amended.beneficiaryTagID, tag.id,
                       "改金额不是改归属：标签必须跟着走（否则用户得重新打一遍）")
    }

    // MARK: - R20：冲销带标签的支出——报表把该笔归入「不计」，未归属不被污染

    func testReversingTaggedExpenseRemovesItFromAttribution() async throws {
        let (store, account) = try await makeStore()
        let tag = try await store.ensureBeneficiaryTag(named: "测试配偶")
        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("tag-reverse-1"), type: .expense,
            amount: Money(unchecked: 8_000, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
        try await store.setBeneficiary(transactionID: tx.id, tagID: tag.id)
        _ = try await store.correct(transactionID: tx.id, mode: .reverse, reason: "记错了")

        let summary = BeneficiaryEngine.summary(
            transactions: try await store.fetchTransactions(),
            tags: try await store.fetchBeneficiaryTags(),
            currency: .cny
        )
        XCTAssertEqual(summary.attributedMinor, 0, "已冲销的支出不能还挂在标签上")
        XCTAssertEqual(summary.unattributedMinor, 0,
                       "也不能被算成「未归属」——它根本不该出现在当期支出里")
        let totalSpending = summary.attributedMinor + summary.unattributedMinor
        XCTAssertTrue(
            BeneficiaryRule.isComplete(summary: summary, totalSpendingMinor: totalSpending),
            "各标签 + 未归属 == 总支出（冲销后都应为 0）"
        )
    }
}
