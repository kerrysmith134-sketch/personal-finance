import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData

/// 第三季 R13–R16：**删除实体的引用完整性**。
///
/// 项目反复踩过的坑：删了一个东西，关联表还指着它的 ID（裸 TEXT 主键、无级联），
/// 于是报表把数字算进一个已经不存在的东西里，或者派生态继续用旧版本号。
final class DeletionIntegrityTests: XCTestCase {
    private let ref = Date(timeIntervalSince1970: 1_760_000_000)

    private func makeStore() async throws -> (LedgerStore, AccountID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        return (store, account.id)
    }

    // MARK: - R13：删分类后，分类拆分不能还指着它

    func testDeletingCategoryRepointsSplitsToFallback() async throws {
        let (store, account) = try await makeStore()
        let groceries = try await store.createCategory(name: "测试购物", kind: .expense)
        let fallbackRow = try await store.findCategory(named: CategoryFallback.name)
        let fallback = try XCTUnwrap(fallbackRow)
        let catB = try await store.createCategory(name: "测试日用", kind: .expense)

        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("split-delete-1"), type: .expense,
            amount: Money(unchecked: 10_000, currency: .cny),
            accountID: account, occurredAt: ref, categoryID: groceries.id, source: .manual
        ))
        try await store.saveCategorySplits(transactionID: tx.id, splits: [
            CategorySplit(categoryID: groceries.id, amountMinor: 6_000),
            CategorySplit(categoryID: catB.id, amountMinor: 4_000),
        ])
        _ = try await store.deleteCategory(groceries.id)

        let splits = try await store.fetchCategorySplits(transactionID: tx.id)
        XCTAssertEqual(splits.count, 2, "拆分不该被删（否则明细解释丢失）")
        XCTAssertFalse(splits.contains { $0.categoryID == groceries.id },
                       "拆分仍指向已删除的分类 → 报表会把钱算进幽灵分类")
        let fallbackPortion = splits.first { $0.categoryID == fallback.id }?.amountMinor
        XCTAssertEqual(fallbackPortion, 6_000, "被删分类的那份应并入「其他」（与交易本身被移动的口径一致）")
        XCTAssertEqual(splits.reduce(0) { $0 + $1.amountMinor }, 10_000, "合计仍须等于交易金额")
    }

    /// 删分类推进版本（既有实现已做）——钉住：否则以版本为键的缓存会继续用旧归属。
    func testDeletingCategoryAdvancesLedgerVersion() async throws {
        let (store, _) = try await makeStore()
        let category = try await store.createCategory(name: "临时类目", kind: .expense)
        let before = try await store.currentLedgerVersion()
        _ = try await store.deleteCategory(category.id)
        let after = try await store.currentLedgerVersion()
        XCTAssertGreaterThan(after, before)
    }

    // MARK: - R14：删受益标签后必须推进版本

    /// 标签删除会改写交易的 `beneficiary_tag_id`（归属口径变了）——
    /// 与分类删除同理，**版本必须推进**，否则快照/小组件继续用旧归属。
    func testDeletingBeneficiaryTagAdvancesLedgerVersion() async throws {
        let (store, account) = try await makeStore()
        let tag = try await store.ensureBeneficiaryTag(named: "测试儿子")
        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("tag-delete-1"), type: .expense,
            amount: Money(unchecked: 2_000, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
        try await store.setBeneficiary(transactionID: tx.id, tagID: tag.id)
        let before = try await store.currentLedgerVersion()
        _ = try await store.deleteBeneficiaryTag(id: tag.id)
        let after = try await store.currentLedgerVersion()
        XCTAssertGreaterThan(
            after, before,
            "删标签改写了交易归属，版本必须推进（否则派生视图继续用旧归属）"
        )
    }

    // MARK: - R15：删标签清引用（既有行为，钉住）

    func testDeletingBeneficiaryTagClearsTransactionReferences() async throws {
        let (store, account) = try await makeStore()
        let tag = try await store.ensureBeneficiaryTag(named: "测试妈妈")
        let tx = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("tag-delete-2"), type: .expense,
            amount: Money(unchecked: 1_500, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
        try await store.setBeneficiary(transactionID: tx.id, tagID: tag.id)
        _ = try await store.deleteBeneficiaryTag(id: tag.id)

        let after = try await store.fetchTransaction(tx.id)
        XCTAssertNil(after?.beneficiaryTagID, "交易上不能留悬空标签 ID")
        let tags = try await store.fetchBeneficiaryTags()
        XCTAssertFalse(tags.contains { $0.id == tag.id })
    }

    // MARK: - R16：删分类后，学到的关键词不能把新交易引向幽灵分类

    /// 关键词学习表按 category_id 指向分类；分类删除后，学习记录若还在，
    /// 下次归类就会把交易记进一个不存在的分类。
    func testDeletingCategoryDoesNotLeaveLearnableKeywordPointingToIt() async throws {
        let (store, account) = try await makeStore()
        let category = try await store.createCategory(name: "测试咖啡", kind: .expense)
        try await store.memorizeClass(keyword: "咖啡", categoryName: category.name, sourceMerchant: nil)
        _ = try await store.deleteCategory(category.id)

        // 学习表里不能再有指向已删除分类的词（JOIN 会把它们隐藏，但新交易归类时会用错）
        let learned = try await store.fetchLearnedClassKeywords()
        XCTAssertFalse(learned.contains { $0.category == category.name },
                       "学到「咖啡 → 测试咖啡」，分类删掉后这个词还指着幽灵分类")
        // 账本能继续正常记录
        _ = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("after-cat-delete"), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny),
            accountID: account, occurredAt: ref, source: .manual
        ))
    }
}
