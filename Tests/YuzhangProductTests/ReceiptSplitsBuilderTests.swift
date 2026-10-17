import Foundation
import os
import XCTest
import YuzhangAI
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// **小票 → 分类拆分**的组装层（TDD）。
///
/// 这一层的职责就一件事：把 OCR 逐行文本变成**合计等于交易金额**的分配，
/// 拿不准就**不拆**。所以每条断言都围绕"它什么时候必须拒绝"。
final class ReceiptSplitsBuilderTests: XCTestCase {
    private let food = CategoryID()
    private let daily = CategoryID()
    private let shopping = CategoryID()

    private var idsByName: [String: CategoryID] {
        ["餐饮": food, "日用": daily, "购物": shopping, "其他": CategoryID()]
    }

    private var categories: [CategoryOption] {
        [CategoryOption(name: "餐饮", kind: "expense", usageCount: 10),
         CategoryOption(name: "日用", kind: "expense", usageCount: 5),
         CategoryOption(name: "购物", kind: "expense", usageCount: 3),
         CategoryOption(name: "其他", kind: "expense", usageCount: 0)]
    }

    private func build(
        lines: [String], totalMinor: Int64, isRetail: Bool = true, gateway: (any LLMGateway)? = nil
    ) async -> ReceiptSplitsBuilder.Outcome {
        await ReceiptSplitsBuilder.build(
            lines: lines, totalMinor: totalMinor, isRetail: isRetail,
            categories: categories, categoryIDsByName: idsByName,
            fallbackCategoryName: "其他", gateway: gateway
        )
    }

    // 轮次 11 · 票种门

    /// **餐饮票不拆**：吃一顿饭"吃了什么菜"对分类归集没有意义。
    /// 这正是用户说的"餐饮消费是不同的逻辑，只需要识别总金额"。
    func testDiningReceiptIsNotSplit() async {
        let lines = ["宫保鸡丁 38.00", "米饭 3.00", "合计 41.00"]
        let outcome = await build(lines: lines, totalMinor: 4_100, isRetail: false)
        XCTAssertTrue(outcome.splits.isEmpty, "餐饮票不该拆")
        XCTAssertNil(outcome.primaryCategoryName)
        XCTAssertFalse(outcome.abandonedBecauseTotalMismatch, "不是'失败'，是'本就不拆'")
    }

    /// 零售票才拆，且**主分类取金额最大的那一份**。
    func testRetailReceiptSplitsAndPrimaryIsLargestShare() async {
        let lines = [
            "薯片 12.00",
            "可乐 8.00",
            "炒锅 80.00",
            "合计 100.00",
        ]
        let outcome = await build(lines: lines, totalMinor: 10_000)
        XCTAssertEqual(outcome.splits.count, 2, "餐饮 + 日用")
        XCTAssertEqual(outcome.primaryCategoryName, "日用", "最大份额是日用（锅 80）")
        XCTAssertEqual(outcome.splits.reduce(0) { $0 + $1.amountMinor }, 10_000)
        XCTAssertEqual(outcome.itemCount, 3)
    }

    // 轮次 12 · 品名要带上（界面展开看得到"为什么算餐饮"）

    func testItemNamesRideAlongForExpandableDetail() async {
        let outcome = await build(lines: ["薯片 12.00", "可乐 8.00"], totalMinor: 2_000)
        let foodSplit = outcome.splits.first { $0.categoryID == food }
        XCTAssertEqual(foodSplit?.itemNames.sorted(), ["可乐", "薯片"])
        XCTAssertEqual(foodSplit?.amountMinor, 2_000)
    }

    // 轮次 13 · 合计守卫（**核心**）

    /// 明细合计与总额差得离谱 → **放弃拆分**，并如实标注。
    func testImplausibleGapAbandonsSplit() async {
        // 明细只有 5 元，总额 100 元：条目显然没读对
        let outcome = await build(lines: ["薯片 5.00"], totalMinor: 10_000)
        XCTAssertTrue(outcome.splits.isEmpty, "差得离谱时必须不拆")
        XCTAssertTrue(outcome.abandonedBecauseTotalMismatch, "要让界面能如实说明'明细没读准'")
    }

    /// 明细合计与总额的**合理**差额（优惠券、未识别条目）归到最大一份，合计必须精确相等。
    func testReasonableGapIsAbsorbedSoTotalStillMatches() async {
        // 明细 3500，总额 4000（差 500 = 优惠/未识别条目）
        let outcome = await build(lines: ["薯片 10.00", "可乐 5.00", "炒锅 20.00"], totalMinor: 4_000)
        XCTAssertEqual(outcome.splits.reduce(0) { $0 + $1.amountMinor }, 4_000,
                       "差额要吸收掉，合计必须等于交易金额")
    }

    /// 连一个可识别的条目都没有 → 不拆（别硬造）。
    func testNoUsableItemsMeansNoSplit() async {
        let outcome = await build(lines: ["合计 50.00", "谢谢惠顾"], totalMinor: 5_000)
        XCTAssertTrue(outcome.splits.isEmpty)
        XCTAssertFalse(outcome.abandonedBecauseTotalMismatch, "本来就没条目，不算'对不上'")
    }

    // 轮次 14 · 未识别品名落兜底

    /// 词典与模型都没认出来的品名必须**落到兜底分类**——
    /// 不然它们的钱就"消失"了，合计对不上、整笔拆分被放弃。
    func testUnknownItemsFallBackSoNothingIsLost() async {
        let outcome = await build(lines: ["某某牌神秘物品 30.00"], totalMinor: 3_000)
        XCTAssertEqual(outcome.splits.count, 1)
        XCTAssertEqual(outcome.splits.first?.amountMinor, 3_000, "一分钱都不能丢")
        XCTAssertEqual(outcome.primaryCategoryName, "其他")
    }

    // 轮次 15 · LLM 只补词典没命中的

    /// 词典命中时**不该叫模型**（省钱、可离线、可解释）。
    func testDictionaryHitsDoNotCallTheModel() async {
        let gateway = CountingGateway()
        _ = await build(lines: ["薯片 12.00", "炒锅 80.00"], totalMinor: 9_200, gateway: gateway)
        XCTAssertEqual(gateway.calls, 0, "词典全命中时不该调用模型")
    }

    /// 有没命中的品名时才叫模型，且是**一次批量**调用（不是一个品名一次）。
    func testUnresolvedItemsTriggerExactlyOneBatchCall() async {
        let gateway = CountingGateway()
        _ = await build(
            lines: ["薯片 12.00", "某某牌神秘物品 30.00", "另一个不认识的东西 20.00"],
            totalMinor: 6_200, gateway: gateway
        )
        XCTAssertEqual(gateway.calls, 1, "剩余品名应一次性批量判，不是一个一个调")
    }

    /// 模型给的分类名**必须是已存在的**——小票不值得为它悄悄改分类体系。
    func testModelInventedCategoryIsNotCreatedOnTheFly() async {
        let gateway = StubGateway(reply: """
        {"assignments":[{"item":"某某牌神秘物品","category":"完全不存在的分类"}]}
        """)
        let outcome = await build(lines: ["某某牌神秘物品 30.00"], totalMinor: 3_000, gateway: gateway)
        XCTAssertEqual(outcome.splits.count, 1)
        XCTAssertEqual(outcome.primaryCategoryName, "其他",
                       "模型给的新分类名不该在小票流程里被建出来，应落兜底")
    }

    /// 模型给出已存在的分类名 → 采用。
    func testModelReplyUsingExistingCategoryIsHonored() async {
        let gateway = StubGateway(reply: """
        {"assignments":[{"item":"某某牌神秘物品","category":"日用"}]}
        """)
        let outcome = await build(lines: ["某某牌神秘物品 30.00"], totalMinor: 3_000, gateway: gateway)
        XCTAssertEqual(outcome.primaryCategoryName, "日用")
        XCTAssertEqual(outcome.splits.first?.categoryID, daily)
    }
}

// MARK: - 测试替身

/// 数调用次数（验证"该不该叫模型"）。
private final class CountingGateway: LLMGateway, @unchecked Sendable {
    private let box = OSAllocatedUnfairLock(initialState: 0)
    var calls: Int { box.withLock { $0 } }

    func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        box.withLock { $0 += 1 }
        // 返回空分类表：模拟"模型也没认出来"
        let payload = #"{"assignments":[]}"#
        return try JSONDecoder().decode(T.self, from: Data(payload.utf8))
    }
}

/// 固定回复（验证"模型给的名字怎么被对待"）。
private final class StubGateway: LLMGateway, @unchecked Sendable {
    private let reply: String
    init(reply: String) { self.reply = reply }

    func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
        return try JSONDecoder().decode(T.self, from: Data(reply.utf8))
    }
}
