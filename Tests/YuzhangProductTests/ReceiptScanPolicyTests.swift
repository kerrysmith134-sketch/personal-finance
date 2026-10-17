import XCTest
import YuzhangDomain
@testable import YuzhangProduct

/// **扫小票的去重策略**（TDD · 第 7 轮）。
///
/// 此前是"内容相同就静默丢弃"。两种情况都会被它踩到：
/// 1. **真的买了两份一样的东西** → 第二张被丢掉，**账少记一笔**（而用户不知道）；
/// 2. 同一张票拍两次 → 结果碰巧是对的，但用户看不出发生了什么。
///
/// 结论：**不能静默丢弃，也不能静默重复** —— 照常入队 + 明确提示。
final class ReceiptScanPolicyTests: XCTestCase {
    private let base = Date(timeIntervalSince1970: 1_800_000_000)

    private func draft(
        amountMinor: Int64?, merchant: String?, date: Date? = nil
    ) -> TransactionDraft {
        TransactionDraft(
            extraction: TransactionExtraction(merchant: merchant),
            resolvedAmount: amountMinor.map { Money(unchecked: $0, currency: .cny) },
            resolvedDate: date ?? base,
            type: .expense
        )
    }

    private func transaction(amountMinor: Int64, merchant: String? = nil, date: Date? = nil) -> Transaction {
        Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: amountMinor, currency: .cny),
            occurredAt: date ?? base, source: .receipt
        )
    }

    // MARK: 核心：不静默丢弃

    /// **真的买了两份**（同日同额同商户）→ 必须入队（不能被丢掉），但提示可能重复。
    func testIdenticalReceiptIsStillEnqueuedWithWarning() {
        let existing = RecordFlow.PendingDraft(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸"), raw: "第一张"
        )
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸"),
            pendingDrafts: [existing], transactions: []
        )
        XCTAssertEqual(decision, .enqueueButWarnPossibleDuplicate(inPending: true),
                       "不能静默丢弃——可能是真的买了两份")
        XCTAssertNotNil(ReceiptScanPolicy.warning(for: decision))
        XCTAssertTrue(ReceiptScanPolicy.warning(for: decision)!.contains("删掉一张"),
                      "要告诉用户怎么处理")
    }

    /// 与**已记账**的一笔相同 → 也提示（可能是重复拍了）。
    func testReceiptMatchingRecordedTransactionWarns() {
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸"),
            pendingDrafts: [], transactions: [transaction(amountMinor: 3_500)]
        )
        XCTAssertEqual(decision, .enqueueButWarnPossibleDuplicate(inPending: false))
        XCTAssertTrue(ReceiptScanPolicy.warning(for: decision)!.contains("已经记过"))
    }

    /// 完全不同的一笔 → 正常入队、无提示。
    func testDifferentChargeEnqueuesQuietly() {
        let existing = RecordFlow.PendingDraft(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸"), raw: "第一张"
        )
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 4_500, merchant: "星巴克"),
            pendingDrafts: [existing], transactions: [transaction(amountMinor: 9_900)]
        )
        XCTAssertEqual(decision, .enqueue)
        XCTAssertNil(ReceiptScanPolicy.warning(for: decision))
    }

    // MARK: 判据的准确度

    /// 金额不同 → 不是重复（哪怕同商户同日）。
    func testDifferentAmountIsNotDuplicate() {
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸"),
            pendingDrafts: [RecordFlow.PendingDraft(draft: draft(amountMinor: 3_600, merchant: "瑞幸"), raw: "x")],
            transactions: []
        )
        XCTAssertEqual(decision, .enqueue)
    }

    /// 日期不同 → 不是重复（隔天的同款咖啡很正常）。
    func testDifferentDayIsNotDuplicate() {
        let yesterday = base.addingTimeInterval(-86_400)
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸", date: base),
            pendingDrafts: [RecordFlow.PendingDraft(
                draft: draft(amountMinor: 3_500, merchant: "瑞幸", date: yesterday), raw: "x"
            )],
            transactions: []
        )
        XCTAssertEqual(decision, .enqueue)
    }

    /// 商户名不同 → 不是重复（同日同额但在两家店）。
    func testDifferentMerchantIsNotDuplicate() {
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸"),
            pendingDrafts: [RecordFlow.PendingDraft(draft: draft(amountMinor: 3_500, merchant: "星巴克"), raw: "x")],
            transactions: []
        )
        XCTAssertEqual(decision, .enqueue)
    }

    /// 一方没有商户名 → **保守地**按"同日同额"提示（宁可多问一句）。
    func testMissingMerchantFallsBackToAmountAndDay() {
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: nil),
            pendingDrafts: [RecordFlow.PendingDraft(draft: draft(amountMinor: 3_500, merchant: "瑞幸"), raw: "x")],
            transactions: []
        )
        XCTAssertEqual(decision, .enqueueButWarnPossibleDuplicate(inPending: true))
    }

    /// 金额缺失（OCR 没读到钱）→ 不能判成重复（否则每张读不出的票都被当重复）。
    func testMissingAmountIsNeverDuplicate() {
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: nil, merchant: "瑞幸"),
            pendingDrafts: [RecordFlow.PendingDraft(draft: draft(amountMinor: nil, merchant: "瑞幸"), raw: "x")],
            transactions: []
        )
        XCTAssertEqual(decision, .enqueue, "读不出金额的票不该被当成重复丢掉")
    }

    /// 已记账的**退款/收入**不该被当成"重复拍了支出"。
    func testNonExpenseRecordedTransactionIsNotDuplicate() {
        let refund = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .refund,
            amount: Money(unchecked: 3_500, currency: .cny), occurredAt: base, source: .receipt
        )
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: "瑞幸"),
            pendingDrafts: [], transactions: [refund]
        )
        XCTAssertEqual(decision, .enqueue)
    }

    /// 币种不同 → 不是重复。
    func testDifferentCurrencyIsNotDuplicate() {
        let usd = Transaction(
            id: TransactionID(), accountID: AccountID(), type: .expense,
            amount: Money(unchecked: 3_500, currency: .usd), occurredAt: base, source: .receipt
        )
        let decision = ReceiptScanPolicy.decide(
            draft: draft(amountMinor: 3_500, merchant: nil), pendingDrafts: [], transactions: [usd]
        )
        XCTAssertEqual(decision, .enqueue)
    }
}
