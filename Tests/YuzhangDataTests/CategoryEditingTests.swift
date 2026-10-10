import XCTest
@testable import YuzhangDomain
@testable import YuzhangShared
@testable import YuzhangData

/// 用户**手动新建分类**的写路径。
///
/// 背景：分类页此前只能重命名/删除（还是藏在滑动里），**新建不了**——
/// 而 `ensureCategory` 是给管道兜底用的，它插入时不带 kind，
/// 于是"用户想加一个收入分类"会被静默落成支出分类。用户报告"这里也做不了编辑"。
final class CategoryEditingTests: XCTestCase {
    private var store: LedgerStore!

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
    }

    /// 新建的支出/收入分类都要带上正确的 kind（这是与 ensureCategory 的关键区别）。
    func testCreatesCategoryWithRequestedKind() async throws {
        let expense = try await store.createCategory(name: "咖啡", kind: .expense)
        let income = try await store.createCategory(name: "副业", kind: .income)
        XCTAssertEqual(expense.kind, .expense)
        XCTAssertEqual(income.kind, .income)

        let all = try await store.fetchCategories()
        XCTAssertEqual(all.first { $0.name == "咖啡" }?.kind, .expense)
        XCTAssertEqual(all.first { $0.name == "副业" }?.kind, .income)
    }

    /// 名字前后空格要去掉（否则会出现" 咖啡"和"咖啡"两个分类）。
    func testTrimsWhitespace() async throws {
        let record = try await store.createCategory(name: "  宠物  ", kind: .expense)
        XCTAssertEqual(record.name, "宠物")
        let found = try await store.findCategory(named: "宠物")
        XCTAssertNotNil(found)
    }

    /// 空名字要**明确报错并带中文说明**（界面直接展示这句话）。
    func testRejectsEmptyNameWithUserFacingMessage() async throws {
        do {
            _ = try await store.createCategory(name: "   ", kind: .expense)
            XCTFail("空名字不该被接受")
        } catch let error as CategoryEditError {
            XCTAssertEqual(error, .emptyName)
            XCTAssertEqual(error.errorDescription, "分类名不能为空")
        }
    }

    /// 重名要拒绝：否则"按名字反查分类"（管道与兜底都依赖它）就不确定了。
    func testRejectsDuplicateName() async throws {
        _ = try await store.createCategory(name: "咖啡", kind: .expense)
        do {
            _ = try await store.createCategory(name: "咖啡", kind: .income)
            XCTFail("重名不该被接受")
        } catch let error as CategoryEditError {
            XCTAssertEqual(error, .duplicateName("咖啡"))
            XCTAssertEqual(error.errorDescription, "已经有「咖啡」这个分类了")
        }
        // 也不能因此多插一条
        let all = try await store.fetchCategories()
        XCTAssertEqual(all.filter { $0.name == "咖啡" }.count, 1)
    }

    /// 新分类排在同 kind 的末尾（不打乱既有顺序，用户刚加的在最后一行能看到）。
    func testNewCategorySortsAfterExistingOnesOfSameKind() async throws {
        _ = try await store.createCategory(name: "甲", kind: .expense)
        _ = try await store.createCategory(name: "乙", kind: .expense)
        let all = try await store.fetchCategories()
        let names = all.map(\.name)
        XCTAssertLessThan(names.firstIndex(of: "甲")!, names.firstIndex(of: "乙")!)
    }

    /// 新建后可以立刻被重命名/删除（同一套界面动作串起来是通的）。
    func testCreatedCategoryCanBeRenamedAndDeleted() async throws {
        // 删除要把账目迁到「其他」，所以库要有预置分类（App 冷启动一定会预置）
        try await store.seedDefaultCategories()
        let record = try await store.createCategory(name: "咖啡", kind: .expense)
        try await store.renameCategory(record.id, to: "咖啡茶饮")
        let renamed = try await store.findCategory(named: "咖啡茶饮")
        XCTAssertNotNil(renamed)
        try await store.deleteCategory(record.id)
        let deleted = try await store.findCategory(named: "咖啡茶饮")
        XCTAssertNil(deleted)
    }

    /// 没有预置分类（无「其他」）时，删除要**明确报错**而不是伪造一个账户错误。
    /// （此前抛的是 accountNotFound + 一个现场生成的随机 UUID，用户看到的是
    /// 「删除分类失败：accountNotFound(386C2413-…)」——说的不是这件事。）
    func testDeleteWithoutFallbackCategoryReportsCategoryProblem() async throws {
        let record = try await store.createCategory(name: "咖啡", kind: .expense)
        do {
            try await store.deleteCategory(record.id)
            XCTFail("没有「其他」时不该假装删成功")
        } catch let error as CategoryEditError {
            XCTAssertEqual(error, .fallbackCategoryMissing)
            XCTAssertEqual(error.errorDescription, "缺少兜底分类「其他」，无法安全迁移该分类下的账目")
        }
        // 失败后分类必须还在（不能删一半）
        let still = try await store.findCategory(named: "咖啡")
        XCTAssertNotNil(still)
    }

    /// 有「其他」时删除：该分类的账目要迁到「其他」，账本不丢数据。
    func testDeleteMovesTransactionsToFallback() async throws {
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny)
        let coffee = try await store.createCategory(name: "咖啡", kind: .expense)
        let fallback = try await store.findCategory(named: CategoryFallback.name)
        let fallbackID = try XCTUnwrap(fallback?.id)

        // 走真实的入账命令（与 App 同一条写路径），而不是手搓一行记录
        let recorded = try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey("cat-edit-1"),
            type: .expense,
            amount: Money(unchecked: 3_500, currency: .cny),
            accountID: account.id,
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            categoryID: coffee.id,
            source: .manual
        ))

        try await store.deleteCategory(coffee.id)

        let loaded = try await store.fetchTransactions()
        XCTAssertEqual(loaded.first { $0.id == recorded.id }?.categoryID, fallbackID,
                       "被删分类的账目必须迁到「其他」")
    }
}
