import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangProduct

/// 证据下钻的可点性：**画了箭头就必须有去处**。
/// 缺陷来源：UI 把冒号前的任意字串当分类名，于是「区间：…」「分类：…」也能点，
/// 点开是一张空列表。修复方式是拿用户真实分类表做校验。
final class AskEvidenceLinkTests: XCTestCase {
    private let categories: Set<String> = ["餐饮", "交通", "购物", "居住"]

    func testRealCategoryLineLinksToItsList() {
        XCTAssertEqual(
            AskEvidenceLink.resolve("餐饮：+¥120，贡献 30%", knownCategories: categories),
            .category("餐饮")
        )
        XCTAssertEqual(
            AskEvidenceLink.resolve("交通:¥18.00", knownCategories: categories),
            .category("交通")
        )
    }

    /// 「区间」「分类」不是分类，不能给箭头（这正是空列表缺陷的根因）。
    func testLabelPrefixesAreNotTreatedAsCategories() {
        XCTAssertEqual(AskEvidenceLink.resolve("区间：2026-10-01 起", knownCategories: categories), .none)
        XCTAssertEqual(AskEvidenceLink.resolve("月份：2026-10", knownCategories: categories), .none)
        XCTAssertEqual(AskEvidenceLink.resolve("口径：与首页同源", knownCategories: categories), .none)
    }

    /// 「分类：餐饮 8 笔」——分类名在值里，应能正确取出来。
    func testCategoryLabelWithNameInValueStillLinks() {
        XCTAssertEqual(
            AskEvidenceLink.resolve("分类：餐饮 8 笔", knownCategories: categories),
            .category("餐饮")
        )
    }

    /// 值里的词不是已知分类时同样不给箭头。
    func testUnknownCategoryInValueDoesNotLink() {
        XCTAssertEqual(AskEvidenceLink.resolve("分类：未知类目 8 笔", knownCategories: categories), .none)
    }

    /// 完全不带冒号的句子（如"与首页数字一致"）没有去处，不能给箭头。
    func testSentenceWithoutSeparatorHasNoDestination() {
        XCTAssertEqual(
            AskEvidenceLink.resolve("与首页「可放心使用」卡上的数字一致（同一处计算，不重复算）", knownCategories: categories),
            .none
        )
        XCTAssertEqual(AskEvidenceLink.resolve("", knownCategories: categories), .none)
    }

    /// 前缀两侧有空格也要认得（引擎与人手写都可能带空格）。
    func testWhitespaceIsTolerated() {
        XCTAssertEqual(
            AskEvidenceLink.resolve(" 餐饮 ： +¥120", knownCategories: categories),
            .category("餐饮")
        )
    }

    // MARK: - 证据节点 → 原始交易（INV-16）

    private func makeTransaction(_ merchant: String) -> Transaction {
        Transaction(
            accountID: AccountID(),
            type: .expense,
            amount: Money(unchecked: 1_200, currency: .cny),
            occurredAt: Date(timeIntervalSince1970: 1_760_000_000),
            source: .manual
        )
    }

    func testTraceLinkFindsTheOriginalTransaction() {
        let tx = makeTransaction("烧烤店")
        XCTAssertEqual(
            LedgerTraceLink.transaction(sourceID: tx.id.rawValue.uuidString, in: [tx])?.id,
            tx.id
        )
        // 大小写不同也要认得（链上来自不同来源）。
        XCTAssertEqual(
            LedgerTraceLink.transaction(sourceID: tx.id.rawValue.uuidString.uppercased(), in: [tx])?.id,
            tx.id
        )
    }

    /// 找不到就必须是 nil——UI 据此**不画箭头**，而不是打开空详情页。
    func testTraceLinkReturnsNilWhenTransactionIsGone() {
        let tx = makeTransaction("烧烤店")
        XCTAssertNil(LedgerTraceLink.transaction(sourceID: TransactionID().rawValue.uuidString, in: [tx]))
        // 派生证据的 sourceID 是引擎名，不是交易。
        XCTAssertNil(LedgerTraceLink.transaction(sourceID: "AskEngine", in: [tx]))
        XCTAssertNil(LedgerTraceLink.transaction(sourceID: "ledger-v12", in: [tx]))
    }

    func testUUIDShapeDetection() {
        XCTAssertTrue(LedgerTraceLink.isUUIDLike(TransactionID().rawValue.uuidString))
        XCTAssertFalse(LedgerTraceLink.isUUIDLike("AskEngine"))
        XCTAssertFalse(LedgerTraceLink.isUUIDLike("ledger-v12"))
        XCTAssertFalse(LedgerTraceLink.isUUIDLike(""))
        // 长度对但分段不对，不能误判。
        XCTAssertFalse(LedgerTraceLink.isUUIDLike("12345678-1234-1234-1234-1234567890"))
    }
}
