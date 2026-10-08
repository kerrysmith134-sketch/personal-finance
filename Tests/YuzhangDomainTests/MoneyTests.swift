import XCTest
@testable import YuzhangDomain

final class MoneyTests: XCTestCase {
    func testCurrencyCodeValidation() {
        XCTAssertNotNil(CurrencyCode(rawValue: "cny"))
        XCTAssertEqual(CurrencyCode(rawValue: "cny")?.rawValue, "CNY")
        XCTAssertNil(CurrencyCode(rawValue: "US"))
        XCTAssertNil(CurrencyCode(rawValue: "USDD"))
        XCTAssertNil(CurrencyCode(rawValue: "12A"))
    }

    func testMoneyRejectsNegative() {
        XCTAssertNil(Money(minorUnits: -1, currency: .cny))
        XCTAssertNotNil(Money(minorUnits: 0, currency: .cny))
        // 3500 = ¥35.00（minor units 语义）
        XCTAssertEqual(Money(minorUnits: 3500, currency: .cny)?.minorUnits, 3500)
    }

    func testAddSubtractSameCurrency() throws {
        let a = try XCTUnwrap(Money(minorUnits: 3500, currency: .cny))
        let b = try XCTUnwrap(Money(minorUnits: 4850, currency: .cny))
        XCTAssertEqual(try MoneyCalculator.add(a, b).minorUnits, 8350)
        XCTAssertEqual(try MoneyCalculator.subtract(b, a).minorUnits, 1350)
    }

    func testCurrencyMismatchThrows() {
        let cny = Money(unchecked: 100, currency: .cny)
        let usd = Money(unchecked: 100, currency: .usd)
        XCTAssertThrowsError(try MoneyCalculator.add(cny, usd)) { error in
            XCTAssertEqual(error as? MoneyError, .currencyMismatch(.cny, .usd))
        }
        // 跨币种必须显式 FX（Phase 3），绝无隐式换算
        XCTAssertThrowsError(try MoneyCalculator.subtract(cny, usd))
    }

    func testSubtractCannotGoNegative() {
        let small = Money(unchecked: 100, currency: .cny)
        let large = Money(unchecked: 200, currency: .cny)
        XCTAssertThrowsError(try MoneyCalculator.subtract(small, large)) { error in
            XCTAssertEqual(error as? MoneyError, .negativeAmount)
        }
    }

    func testStrongTypedIDs() {
        // 类型隔离是编译期属性：transaction.accountID = goalID 这类代码无法通过编译。
        // 这里仅验证同 UUID 构造的不同 ID 类型各自保有类型信息。
        let accountID = AccountID()
        let transactionID = TransactionID(accountID.rawValue)
        XCTAssertEqual(transactionID.rawValue, accountID.rawValue)
        XCTAssertEqual(accountID, AccountID(accountID.rawValue))
    }

    func testExtractionIsNotTransaction() {
        // 三层边界：Extraction 属于 inference，与 Transaction 类型隔离。
        var extraction = TransactionExtraction()
        extraction.amount = MoneyCandidate(minorUnits: 3500, currency: .cny, confidence: FieldConfidence(0.9))
        extraction.dateExpression = "昨天晚上"
        XCTAssertEqual(extraction.amount?.confidence.value ?? 0, 0.9, accuracy: 1e-9)
    }
}
