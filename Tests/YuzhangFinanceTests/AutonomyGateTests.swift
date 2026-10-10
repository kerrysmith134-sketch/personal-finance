import XCTest
import Foundation
import YuzhangDomain
import YuzhangShared
@testable import YuzhangData
@testable import YuzhangFinance

/// 第 1 轮 TDD：**自主授权必须真的改变行为**。
///
/// 缺陷来源（本轮发现）：档位表此前只是只读展示；我把它做成可编辑之后，
/// `Capability` 在整个 Finance 层被引用 **0 次**——没有任何执行路径读它。
/// 也就是说那个设置页是**假的**：用户以为收紧了权限，行为一点没变。
/// 这比"没有这个设置"更糟，因为它消耗信任。
final class AutonomyGateTests: XCTestCase {

    // MARK: 闸门本身

    private struct FixedLevels: AutonomyLevelProviding {
        let values: [Capability: AutonomyLevel]
        func level(for capability: Capability) -> AutonomyLevel { values[capability] ?? .confirm }
    }

    /// 「需确认」的含义就是"动手前一定先问"——不能算作可以自主行动。
    func testConfirmAndBelowRequireAsking() {
        for level in [AutonomyLevel.observe, .explain, .suggest, .prepare, .confirm] {
            let gate = AutonomyGate(levels: FixedLevels(values: [.categorization: level]))
            XCTAssertFalse(gate.mayActWithoutAsking(.categorization), "\(level) 不该被当成可以自己做")
            XCTAssertNotNil(gate.reasonForAsking(.categorization))
        }
    }

    /// 只有 auto 及以上才算"不用问"。
    func testAutoAndAboveMayActWithoutAsking() {
        for level in [AutonomyLevel.auto, .delegate] {
            let gate = AutonomyGate(levels: FixedLevels(values: [.categorization: level]))
            XCTAssertTrue(gate.mayActWithoutAsking(.categorization))
            XCTAssertNil(gate.reasonForAsking(.categorization))
        }
    }

    /// 默认（未注入）＝冻结档位：分类是 auto（沿用既有行为，不能因为加了闸门就把老行为改掉）。
    func testDefaultGateFollowsFrozenDefaults() {
        let gate = AutonomyGate()
        XCTAssertTrue(gate.mayActWithoutAsking(.categorization))
        XCTAssertFalse(gate.mayActWithoutAsking(.transaction))
        XCTAssertFalse(gate.mayActWithoutAsking(.transfer))
    }

    // MARK: 闸门 × 记账管线（真实行为）

    private func makePipeline(_ gate: AutonomyGate) async throws -> (RecordPipeline, LedgerStore, MerchantID) {
        let store = try LedgerStore(inMemory: true)
        try await store.seedDefaultCategories()
        let account = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        _ = account
        // 先造一条"学到的商户分类"：星巴克 → 咖啡饮品
        let coffee = try await store.ensureCategory(named: "咖啡饮品")
        let merchant = try await store.upsertMerchant(name: "星巴克", categoryID: coffee.id)
        let pipeline = RecordPipeline(
            ledger: store, merchants: store, categories: store,
            clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)),
            autonomy: gate
        )
        return (pipeline, store, merchant.id)
    }

    /// 默认档位（auto）：沿用既有行为——学到的商户分类会被自动套用。
    func testAutoCategorizationStillAppliesUnderFrozenDefaults() async throws {
        let (pipeline, store, _) = try await makePipeline(AutonomyGate())
        let draft = try await pipeline.draft(from: "星巴克 35")
        let coffee = try await store.findCategory(named: "咖啡饮品")
        XCTAssertEqual(draft.resolvedCategoryID, coffee?.id, "默认档位下应自动套用学到的分类")
        XCTAssertTrue(draft.notes.isEmpty)
    }

    /// **核心**：把「自动分类」调成"给建议"之后，管线就不能再替用户填分类。
    func testLoweringCategorizationStopsAutoFillAndExplainsWhy() async throws {
        let gate = AutonomyGate(levels: FixedLevels(values: [.categorization: .suggest]))
        let (pipeline, store, _) = try await makePipeline(gate)
        let draft = try await pipeline.draft(from: "星巴克 35")
        let coffee = try await store.findCategory(named: "咖啡饮品")

        XCTAssertNotEqual(draft.resolvedCategoryID, coffee?.id,
                          "用户调低成「给建议」后，引擎不该再自动填学到的分类")
        XCTAssertFalse(draft.notes.isEmpty, "必须说明为什么这次没自动填，否则看起来像坏了")
        XCTAssertTrue(draft.notes.contains { $0.contains("自主授权") }, draft.notes.joined(separator: "；"))
    }

    /// 调低之后仍然**兜底**到「其他」是对的：用户要的是"别替我做决定"，
    /// 不是"让这笔账没有分类"（没有分类会让报表出现空档）。
    func testLoweringStillKeepsFallbackCategory() async throws {
        let gate = AutonomyGate(levels: FixedLevels(values: [.categorization: .suggest]))
        let (pipeline, _, _) = try await makePipeline(gate)
        let draft = try await pipeline.draft(from: "星巴克 35")
        XCTAssertNotNil(draft.resolvedCategoryID, "仍应有兜底分类（「其他」）")
    }
}
