import XCTest
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 第 2 轮 TDD：**删除/重命名分类时的跨表引用完整性**。
///
/// 线索：`deleteCategory` 只处理了 `transactions` 与 `merchants`，
/// 而 `category_budgets.category_id` 在 schema 里**没有** `REFERENCES categories(id)`
/// （是个裸 TEXT 主键）——那删分类之后，预算行会变成孤儿吗？
/// 孤儿会带来"看不见的预算"：引擎照旧算它，界面却没有分类可以显示。
final class CategoryReferenceIntegrityTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
    }

    /// 删掉带预算的分类 → 预算不能继续作为一个"活着的预算"存在。
    func testDeletingCategoryRemovesItsBudget() async throws {
        let coffee = try await store.createCategory(name: "咖啡", kind: .expense)
        try await store.setCategoryBudget(categoryID: coffee.id, monthlyMinor: 30_000)
        var budgets = try await store.fetchCategoryBudgets()
        XCTAssertEqual(budgets.count, 1, "前置：预算已设上")

        try await store.deleteCategory(coffee.id)

        budgets = try await store.fetchCategoryBudgets()
        XCTAssertTrue(budgets.isEmpty,
                      "分类已删，预算必须一起清掉；否则会留下孤儿预算（引擎照算、界面没处显示）")
    }

    /// 给不存在的分类设预算 → 应当拒绝（否则直接就能造孤儿）。
    func testSettingBudgetForUnknownCategoryIsRejected() async throws {
        let ghost = CategoryID()
        do {
            try await store.setCategoryBudget(categoryID: ghost, monthlyMinor: 10_000)
            let orphans = try await store.fetchCategoryBudgets().filter { $0.categoryID == ghost }
            XCTAssertTrue(orphans.isEmpty,
                          "不存在的分类不该被写进预算表（当前实现会写进去，等着本条失败）")
        } catch {
            // 抛错也是可接受的行为——只要别静默写入
        }
    }

    /// 重命名分类：预算、交易、商户映射都必须跟着指向同一个 ID（按 ID 关联，不该出现悬空）。
    func testRenameKeepsReferencesIntact() async throws {
        let coffee = try await store.createCategory(name: "咖啡", kind: .expense)
        try await store.setCategoryBudget(categoryID: coffee.id, monthlyMinor: 30_000)
        let merchant = try await store.upsertMerchant(name: "瑞幸", categoryID: coffee.id)

        try await store.renameCategory(coffee.id, to: "咖啡茶饮")

        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertEqual(budgets.first?.categoryID, coffee.id, "预算仍指向同一分类")
        let reloaded = try await store.findMerchant(normalizedName: "瑞幸")
        XCTAssertEqual(reloaded?.defaultCategoryID, coffee.id, "商户映射仍指向同一分类")
        let name = try await store.findCategoryName(coffee.id)
        XCTAssertEqual(name, "咖啡茶饮", "按 ID 反查要拿到新名字")
    }

    /// 删除分类后，商户的默认分类不能指向一个已不存在的分类（悬空外键）。
    func testDeletingCategoryRepointsMerchantsAndLeavesNoDanglingIDs() async throws {
        let coffee = try await store.createCategory(name: "咖啡", kind: .expense)
        _ = try await store.upsertMerchant(name: "瑞幸", categoryID: coffee.id)

        try await store.deleteCategory(coffee.id)

        let merchant = try await store.findMerchant(normalizedName: "瑞幸")
        if let categoryID = merchant?.defaultCategoryID {
            let name = try await store.findCategoryName(categoryID)
            XCTAssertNotNil(name, "商户的默认分类必须仍然存在（悬空 ID 会让它永远归不了类）")
        }
    }

    /// 「其他」不可删（兜底），且删它不能把预算等一并带走。
    func testFallbackCategoryCannotBeDeleted() async throws {
        let fallback = try await store.findCategory(named: CategoryFallback.name)
        let fallbackID = try XCTUnwrap(fallback?.id)
        try await store.setCategoryBudget(categoryID: fallbackID, monthlyMinor: 50_000)

        try await store.deleteCategory(fallbackID)

        let still = try await store.findCategory(named: CategoryFallback.name)
        XCTAssertNotNil(still, "「其他」是兜底分类，不能被删掉")
        let budgets = try await store.fetchCategoryBudgets()
        XCTAssertEqual(budgets.first?.categoryID, fallbackID)
    }
}
