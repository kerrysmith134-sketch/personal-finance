import XCTest
import YuzhangDomain
@testable import YuzhangFinance

/// 可执行提议的检测器：**只报信号最强的重复记账**。
/// 误报的代价是用户点"冲销"后真的改错了账，所以这里宁严勿松。
final class ActionProposalEngineTests: XCTestCase {
    private let cny = CurrencyCode.cny
    private let account = AccountID()
    private let base = Date(timeIntervalSince1970: 1_780_000_000)

    private func tx(
        _ minor: Int64,
        createdOffset: TimeInterval = 0,
        occurredOffset: TimeInterval = 0,
        merchant: MerchantID? = nil,
        note: String? = nil,
        type: TransactionType = .expense
    ) -> Transaction {
        Transaction(
            accountID: account, type: type,
            amount: Money(unchecked: minor, currency: cny),
            occurredAt: base.addingTimeInterval(occurredOffset),
            merchantID: merchant, note: note, source: .manual,
            createdAt: base.addingTimeInterval(createdOffset)
        )
    }

    func testDetectsDuplicateRecordedWithinWindow() {
        let merchant = MerchantID()
        let first = tx(3_800, createdOffset: 0, merchant: merchant)
        let second = tx(3_800, createdOffset: 60, merchant: merchant)
        let actions = ActionProposalEngine.duplicateCandidates(
            transactions: [first, second], merchantNames: [merchant: "咖啡店"]
        )
        XCTAssertEqual(actions.count, 1)
        XCTAssertEqual(actions.first?.targetTransactionID, second.id, "冲销较晚录入的那笔")
        XCTAssertEqual(actions.first?.keepTransactionID, first.id)
        XCTAssertTrue(actions.first?.evidence.first?.contains("咖啡店") == true)
    }

    /// 录入时间相隔很久（比如隔天又喝了一杯同价咖啡）不算重复。
    func testDoesNotFlagWhenRecordedFarApart() {
        let merchant = MerchantID()
        let first = tx(3_800, createdOffset: 0, merchant: merchant)
        let second = tx(3_800, createdOffset: 26 * 3_600, merchant: merchant)
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [first, second], merchantNames: [merchant: "咖啡店"]
        ).isEmpty)
    }

    func testDifferentAmountOrLabelAreNotDuplicates() {
        let merchant = MerchantID()
        let other = MerchantID()
        let a = tx(3_800, createdOffset: 0, merchant: merchant)
        let b = tx(3_900, createdOffset: 30, merchant: merchant)   // 金额不同
        let c = tx(3_800, createdOffset: 40, merchant: other)      // 商户不同
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [a, b, c], merchantNames: [merchant: "咖啡店", other: "面馆"]
        ).isEmpty)
    }

    /// 已冲销/删除的记录不再提（`countsTowardTotals` 为 false）。
    func testIgnoresNonCountedTransactions() {
        let merchant = MerchantID()
        var first = tx(3_800, createdOffset: 0, merchant: merchant)
        first.financialStatus = .reversed
        let second = tx(3_800, createdOffset: 60, merchant: merchant)
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [first, second], merchantNames: [merchant: "咖啡店"]
        ).isEmpty)
    }

    /// 收入重复不在本轮范围（语义不同：可能是两笔到账）。
    func testIgnoresIncome() {
        let merchant = MerchantID()
        let a = tx(100_000, createdOffset: 0, merchant: merchant, type: .income)
        let b = tx(100_000, createdOffset: 30, merchant: merchant, type: .income)
        XCTAssertTrue(ActionProposalEngine.duplicateCandidates(
            transactions: [a, b], merchantNames: [merchant: "公司"]
        ).isEmpty)
    }

    /// 同一秒录三笔（连点）时，应为后两笔各生成一条，且都指向最早那笔为保留项。
    func testTripleTapProducesTwoProposals() {
        let merchant = MerchantID()
        let first = tx(1_200, createdOffset: 0, merchant: merchant)
        let second = tx(1_200, createdOffset: 5, merchant: merchant)
        let third = tx(1_200, createdOffset: 9, merchant: merchant)
        let actions = ActionProposalEngine.duplicateCandidates(
            transactions: [first, second, third], merchantNames: [merchant: "便利店"]
        )
        XCTAssertEqual(actions.count, 2)
        XCTAssertTrue(actions.allSatisfy { $0.keepTransactionID == first.id })
    }
}
