import XCTest
import YuzhangDomain
import YuzhangShared
@testable import YuzhangFinance

/// 第 34-39 轮：几个"看起来不会出事"的地方。
/// 这些断言的作用不是证明代码对，而是**把行为钉住**，改动时立刻知道哪里变了。
final class Round34to39Tests: XCTestCase {

    // 第 34 轮：非法浮点不许崩，要如实说"显示不了"。
    func testNonFiniteYuanRendersPlaceholder() {
        XCTAssertEqual(MoneyText.format(yuan: .nan), "¥—")
        XCTAssertEqual(MoneyText.format(yuan: .infinity), "¥—")
        XCTAssertEqual(MoneyText.format(yuan: 1e30), "¥—")
    }

    // 第 35 轮：零金额的带币种渲染没有负号残留（"USD 0" 而不是 "-USD 0"）。
    func testZeroAmountHasNoSign() {
        XCTAssertEqual(MoneyText.format(minor: 0, currencyCode: "USD"), "USD 0")
        XCTAssertEqual(MoneyText.format(minor: 0), "¥0")
    }

    // 第 36 轮：事实包的区间标签由调用方给（传什么就写什么，不硬编码"本月"）。
    func testPeriodLabelIsHonored() {
        let reference = Date(timeIntervalSince1970: 1_772_000_000)
        let facts = InsightFactBuilder.build(
            transactions: [
                Transaction(
                    accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: 10_000, currency: .cny),
                    occurredAt: reference.addingTimeInterval(-86_400), source: .manual
                ),
                Transaction(
                    accountID: AccountID(), type: .expense,
                    amount: Money(unchecked: 5_000, currency: .cny),
                    occurredAt: reference.addingTimeInterval(-10 * 86_400), source: .manual
                ),
            ],
            categories: [], goals: [], recurring: [], forecast: nil,
            current: DateInterval(start: reference.addingTimeInterval(-3 * 86_400), end: reference),
            baseline: DateInterval(
                start: reference.addingTimeInterval(-33 * 86_400),
                end: reference.addingTimeInterval(-3 * 86_400)
            ),
            reference: reference, periodLabel: "最近三天"
        )
        let s1 = facts.fact(id: "S1")?.text ?? ""
        XCTAssertTrue(s1.contains("最近三天"), "调用方给的标签必须生效：\(s1)")
        XCTAssertFalse(s1.contains("本月至今"), "不该偷偷写回硬编码文案：\(s1)")
    }

    // 第 37 轮：被删除/冲销的记录不参与"重复记账"检测（否则会反复来提）。
    func testDeletedTransactionIsNotDuplicateSource() {
        let merchant = MerchantID()
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        var deleted = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 3_800, currency: .cny),
            occurredAt: base, merchantID: merchant, source: .manual,
            financialStatus: .deleted, createdAt: base
        )
        deleted.financialStatus = .deleted
        let alive = Transaction(
            accountID: deleted.accountID, type: .expense,
            amount: Money(unchecked: 3_800, currency: .cny),
            occurredAt: base, merchantID: merchant, source: .manual,
            createdAt: base.addingTimeInterval(30)
        )
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [deleted, alive], merchantNames: [merchant: "咖啡店"]
        ).isEmpty)
    }

    // 第 38 轮：候选 id 是**稳定**的（同输入同 id），否则"不用了"记不住、会反复打扰。
    func testProposalIDsAreStableAcrossRuns() {
        let merchant = MerchantID()
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        let a = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 3_800, currency: .cny),
            occurredAt: base, merchantID: merchant, source: .manual, createdAt: base
        )
        let b = Transaction(
            accountID: a.accountID, type: .expense,
            amount: Money(unchecked: 3_800, currency: .cny),
            occurredAt: base, merchantID: merchant, source: .manual,
            createdAt: base.addingTimeInterval(30)
        )
        let first = ActionProposalEngine.duplicateCandidates(transactions: [a, b], merchantNames: [merchant: "咖啡店"])
        let second = ActionProposalEngine.duplicateCandidates(transactions: [a, b], merchantNames: [merchant: "咖啡店"])
        XCTAssertEqual(first.map(\.id), second.map(\.id))
        XCTAssertEqual(first.first?.id, "dup:\(b.id.rawValue.uuidString)")
    }

    // 第 39 轮：未分类候选的 id 只依赖标签（换批次不会让"不用了"失效）。
    func testUncategorizedIDDependsOnlyOnLabel() {
        let base = Date(timeIntervalSince1970: 1_780_000_000)
        let one = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 1_000, currency: .cny),
            occurredAt: base, note: "便利店", source: .manual
        )
        let two = Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 2_000, currency: .cny),
            occurredAt: base.addingTimeInterval(-86_400), note: "便利店", source: .manual
        )
        XCTAssertEqual(
            ActionProposalEngine.uncategorizedCandidates(transactions: [one], reference: base).first?.id,
            ActionProposalEngine.uncategorizedCandidates(transactions: [two], reference: base).first?.id
        )
    }
}
