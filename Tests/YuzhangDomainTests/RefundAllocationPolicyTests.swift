import XCTest
@testable import YuzhangDomain

/// P0-6：退款分配规则（可追溯 + 不许连错）。
final class RefundAllocationPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private let refundID = TransactionID()

    private func expense(_ id: TransactionID = TransactionID(), amount: Int64 = 149_800,
                         currency: CurrencyCode = .cny,
                         status: FinancialStatus = .active,
                         reimbursement: ReimbursementStatus = .notApplicable) -> Transaction {
        var t = Transaction(
            id: id, accountID: AccountID(), type: .expense,
            amount: Money(unchecked: amount, currency: currency), occurredAt: now, source: .manual
        )
        t.financialStatus = status
        t.reimbursement = reimbursement
        return t
    }

    func testValidAllocationPasses() throws {
        XCTAssertNoThrow(try RefundAllocationPolicy.validate(
            refundAmountMinor: 149_800, refundCurrency: .cny,
            refundTransactionID: refundID, original: expense()
        ))
    }

    func testPartialAllocationPassesWhenWithinRemaining() throws {
        let original = expense(amount: 100_000)
        XCTAssertNoThrow(try RefundAllocationPolicy.validate(
            refundAmountMinor: 40_000, refundCurrency: .cny,
            refundTransactionID: refundID, original: original, alreadyAllocatedMinor: 50_000
        ))
    }

    func testOverAllocationIsRejected() {
        let original = expense(amount: 100_000)
        XCTAssertThrowsError(try RefundAllocationPolicy.validate(
            refundAmountMinor: 60_000, refundCurrency: .cny,
            refundTransactionID: refundID, original: original, alreadyAllocatedMinor: 50_000
        )) { error in
            XCTAssertEqual(error as? RefundAllocationError,
                           .overAllocation(remaining: 50_000, requested: 60_000))
        }
    }

    func testCurrencyMismatchIsRejected() {
        XCTAssertThrowsError(try RefundAllocationPolicy.validate(
            refundAmountMinor: 149_800, refundCurrency: .usd,
            refundTransactionID: refundID, original: expense(currency: .cny)
        )) { error in
            XCTAssertEqual(error as? RefundAllocationError,
                           .currencyMismatch(original: .cny, refund: .usd))
        }
    }

    func testSelfLinkIsRejected() {
        let id = TransactionID()
        XCTAssertThrowsError(try RefundAllocationPolicy.validate(
            refundAmountMinor: 1_000, refundCurrency: .cny,
            refundTransactionID: id, original: expense(id)
        )) { error in
            XCTAssertEqual(error as? RefundAllocationError, .selfLink)
        }
    }

    func testNonExpenseOriginalIsRejected() {
        let income = Transaction(
            accountID: AccountID(), type: .income,
            amount: Money(unchecked: 100_000, currency: .cny), occurredAt: now, source: .manual
        )
        XCTAssertThrowsError(try RefundAllocationPolicy.validate(
            refundAmountMinor: 50_000, refundCurrency: .cny,
            refundTransactionID: refundID, original: income
        )) { error in
            XCTAssertEqual(error as? RefundAllocationError, .originalNotExpense)
        }
    }

    func testVoidedOriginalIsRejected() {
        XCTAssertThrowsError(try RefundAllocationPolicy.validate(
            refundAmountMinor: 1_000, refundCurrency: .cny,
            refundTransactionID: refundID, original: expense(status: .reversed)
        )) { error in
            guard case .originalNotSettleable? = error as? RefundAllocationError else {
                return XCTFail("期望 originalNotSettleable，实际 \(error)")
            }
        }
    }

    /// 拆分：一笔退款冲两笔支出，剩余额如实返回（不允许悄悄吞掉未分配部分）。
    func testAllocateSplitsAcrossCandidatesAndReportsRemainder() throws {
        let a = expense(amount: 60_000)
        let b = expense(amount: 60_000)
        let result = try RefundAllocationPolicy.allocate(
            refundAmountMinor: 150_000, refundCurrency: .cny,
            refundTransactionID: refundID,
            candidates: [(a, 0), (b, 0)]
        )
        XCTAssertEqual(result.allocations.map(\.amountMinor), [60_000, 60_000])
        XCTAssertEqual(result.unallocatedMinor, 30_000, "未分配部分必须如实上报")
        XCTAssertEqual(result.allocations.map(\.originalTransactionID), [a.id, b.id])
    }
}
