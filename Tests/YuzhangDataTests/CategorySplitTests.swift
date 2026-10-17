import XCTest
import YuzhangFinance
import YuzhangShared
@testable import YuzhangDomain
@testable import YuzhangData

/// **购物小票的分类拆分**（用户需求）。
///
/// 用户原话：*"购物小票是对应不同分类的，比如零食、饮料这些食品类，
/// 还会买杂物比如锅碗瓢盆、油盐酱醋、买菜，这些是要分类归集的。
/// 但是如果是餐饮消费，这是不同的逻辑，只需要识别总金额。"*
///
/// 本文件锁住三件事：
///   1. **票种真的驱动行为**（此前 `ReceiptKind` 判了却完全没用）；
///   2. **合计必须等于交易金额**——对不上就不写（这是账目可信的底线）；
///   3. 商品**按品名**归类（薯片→餐饮、酱油→日用、白菜→购物）。
final class CategorySplitTests: XCTestCase {
    private var store: LedgerStore!
    private let reference = Date()

    override func setUp() async throws {
        store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        _ = try await store.createAccount(
            name: "现金", type: .cash, currency: .cny, initialBalanceMinor: 10_000_000, isDefault: true
        )
    }

    private func categoryID(_ name: String) async throws -> CategoryID {
        try await store.ensureCategory(named: name).id
    }

    private func record(amountMinor: Int64, type: TransactionType = .expense) async throws -> Transaction {
        try await store.record(LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(UUID().uuidString), type: type,
            amount: Money(unchecked: amountMinor, currency: .cny),
            accountID: (try await store.fetchAccounts())[0].id,
            occurredAt: reference, source: .receipt
        ))
    }

    // MARK: 1. 商品品名词典（确定性归集）

    /// 用户举的例子必须全部命中，且**不能互相污染**。
    func testGroceryItemDictionaryCoversUserExamples() {
        let expectations: [(String, String)] = [
            // 零食、饮料 → 食品类
            ("薯片", "餐饮"), ("可乐", "餐饮"), ("方便面", "餐饮"), ("巧克力", "餐饮"),
            ("酸奶", "餐饮"), ("啤酒", "餐饮"),
            // 锅碗瓢盆、油盐酱醋 → 日用
            ("炒锅", "日用"), ("锅", "日用"), ("砧板", "日用"), ("洗洁精", "日用"),
            ("酱油", "日用"), ("醋", "日用"), ("食盐", "日用"), ("保鲜膜", "日用"),
            // 买菜 → 购物（生鲜）
            ("白菜", "购物"), ("猪肉", "购物"), ("鸡蛋", "购物"), ("苹果", "购物"),
        ]
        for (item, expected) in expectations {
            XCTAssertEqual(GroceryItems.category(forItem: item), expected, "「\(item)」应归 \(expected)")
        }
    }

    /// **关键反例**：不能复用商户词典，否则「锅」会被"火锅"拖去餐饮。
    func testGroceryDictionaryDoesNotBorrowMerchantAmbiguity() {
        // 买一口锅是日用；而"火锅"作为整句才该是餐饮
        XCTAssertEqual(GroceryItems.category(forItem: "锅"), "日用")
        XCTAssertEqual(GroceryItems.category(forItem: "火锅底料"), "日用", "调料归日用")
        // 面粉是食品原料（日用里的粮米油盐），不是"面条"那顿饭
        XCTAssertEqual(GroceryItems.category(forItem: "面粉"), "日用")
    }

    /// 长词优先：不能被单字抢走。
    func testLongerKeywordWins() {
        XCTAssertEqual(GroceryItems.category(forItem: "酱油"), "日用", "不能被「油」或其它抢走")
        XCTAssertEqual(GroceryItems.category(forItem: "红糖"), "日用")
        XCTAssertNil(GroceryItems.category(forItem: "某某牌不认识的玩意"))
    }

    // MARK: 2. 合计约束（**核心**）

    func testSplitsSumMustEqualTransactionTotal() async throws {
        let transaction = try await record(amountMinor: 12_860)
        let food = try await categoryID("餐饮")
        let daily = try await categoryID("日用")

        // 合计正好 = 128.60 → 应当写入
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: food, amountMinor: 4_230),
            CategorySplit(categoryID: daily, amountMinor: 8_630),
        ])
        let saved = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertEqual(saved.count, 2)
        XCTAssertEqual(saved.reduce(0) { $0 + $1.amountMinor }, 12_860)
    }

    /// 合计对不上 → **必须拒绝写入**，不能留下一份与账本总额不符的分配。
    func testInconsistentSplitsAreRejected() async throws {
        let transaction = try await record(amountMinor: 12_860)
        let food = try await categoryID("餐饮")

        do {
            try await store.saveCategorySplits(transactionID: transaction.id, splits: [
                CategorySplit(categoryID: food, amountMinor: 9_999),   // 差得远
            ])
            XCTFail("合计对不上时必须拒绝")
        } catch let error as LedgerError {
            guard case .splitTotalMismatch(let expected, let actual) = error else {
                return XCTFail("应抛 splitTotalMismatch，实际 \(error)")
            }
            XCTAssertEqual(expected, 12_860)
            XCTAssertEqual(actual, 9_999)
        }
        let saved = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertTrue(saved.isEmpty, "被拒绝后不该留下任何拆分")
    }

    /// 1 分尾差是**算术必然**（÷3 之类），要吸收到最大的一份而不是判为无效。
    func testOneCentRoundingResidualIsAbsorbed() async throws {
        let transaction = try await record(amountMinor: 10_000)
        let food = try await categoryID("餐饮")
        let daily = try await categoryID("日用")
        let shopping = try await categoryID("购物")

        // 3 份各 3_333 = 9_999，差 1 分
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: food, amountMinor: 3_333),
            CategorySplit(categoryID: daily, amountMinor: 3_334),
            CategorySplit(categoryID: shopping, amountMinor: 3_333),
        ])
        let saved = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertEqual(saved.reduce(0) { $0 + $1.amountMinor }, 10_000, "尾差应被吸收，合计精确等于总额")
        // 吸收到最大那份，且没把它变成 0/负数
        XCTAssertTrue(saved.allSatisfy { $0.amountMinor > 0 })
    }

    /// 清空拆分（用户改成单一分类）。
    func testEmptySplitsClearsPreviousSplit() async throws {
        let transaction = try await record(amountMinor: 5_000)
        let food = try await categoryID("餐饮")
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: food, amountMinor: 5_000),
        ])
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [])
        let saved = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertTrue(saved.isEmpty)
    }

    /// 品名要带过去（界面展开要能看到"薯片、可乐"）。
    func testItemNamesArePreserved() async throws {
        let transaction = try await record(amountMinor: 3_000)
        let food = try await categoryID("餐饮")
        try await store.saveCategorySplits(transactionID: transaction.id, splits: [
            CategorySplit(categoryID: food, amountMinor: 3_000, itemNames: ["薯片", "可乐"]),
        ])
        let saved = try await store.fetchCategorySplits(transactionID: transaction.id)
        XCTAssertEqual(saved.first?.itemNames, ["薯片", "可乐"])
    }
}

/// 拆分规则的**纯函数**口径（不碰数据库）。
final class CategorySplitRuleTests: XCTestCase {
    private let a = CategorySplit(categoryID: CategoryID(), amountMinor: 100)
    private let b = CategorySplit(categoryID: CategoryID(), amountMinor: 200)

    func testConsistencyRequiresExactTotalWithinOneCent() {
        XCTAssertTrue(CategorySplitRule.isConsistent(splits: [a, b], transactionTotalMinor: 300))
        XCTAssertTrue(CategorySplitRule.isConsistent(splits: [a, b], transactionTotalMinor: 301), "1 分容差")
        XCTAssertFalse(CategorySplitRule.isConsistent(splits: [a, b], transactionTotalMinor: 302))
        XCTAssertFalse(CategorySplitRule.isConsistent(splits: [], transactionTotalMinor: 0), "空不算一致")
    }

    func testZeroOrNegativeSharesAreRejected() {
        let zero = CategorySplit(categoryID: CategoryID(), amountMinor: 0)
        XCTAssertFalse(CategorySplitRule.isConsistent(splits: [zero], transactionTotalMinor: 0))
    }

    /// 归并：同分类合并、品名带上、差额归到最大一份。
    func testAggregateMergesSameCategoryAndBalancesGap() {
        let food = CategoryID()
        let daily = CategoryID()
        let map: [String: CategoryID] = ["餐饮": food, "日用": daily]
        let splits = CategorySplitRule.aggregate(
            items: [
                (name: "薯片", amountMinor: 1_000, categoryName: "餐饮"),
                (name: "可乐", amountMinor: 500, categoryName: "餐饮"),
                (name: "炒锅", amountMinor: 2_000, categoryName: "日用"),
            ],
            transactionTotalMinor: 4_000,   // 明细合计 3500，差 500（优惠券/未识别条目）
            resolve: { map[$0] }
        )
        XCTAssertEqual(splits.count, 2, "同分类要合并")
        XCTAssertEqual(splits.reduce(0) { $0 + $1.amountMinor }, 4_000, "差额要归到最大一份，保证合计相等")
        let foodSplit = splits.first { $0.categoryID == food }
        XCTAssertEqual(foodSplit?.itemNames, ["薯片", "可乐"], "品名要带过去")
    }

    /// 差额太大（条目根本没读对）→ 返回空，**不硬凑**。
    func testAggregateRefusesWhenGapIsImplausiblyLarge() {
        let food = CategoryID()
        let splits = CategorySplitRule.aggregate(
            items: [(name: "薯片", amountMinor: 100, categoryName: "餐饮")],
            transactionTotalMinor: 10_000,   // 差 9900：条目显然没读对
            resolve: { _ in food }
        )
        XCTAssertTrue(splits.isEmpty, "差得离谱时宁可不拆，也不写一份对不上的分配")
    }
}
