import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangProduct

/// A-13：同一句话在一天里说两次很常见（两杯咖啡）——不能拦截，
/// 但"可能又记了一遍"必须能被提示出来。
final class DuplicateDetectorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    private func tx(_ text: String?, _ minutesAgo: Double, _ minor: Int64 = 3_500) -> Transaction {
        Transaction(
            accountID: AccountID(), type: .expense,
            amount: Money(unchecked: minor, currency: .cny),
            occurredAt: now.addingTimeInterval(-minutesAgo * 60),
            rawInput: text, source: .text
        )
    }

    func testSameUtteranceWithinWindowIsSuspected() {
        let recorded = tx("咖啡 35", 0)
        let suspect = DuplicateDetector.suspectedDuplicate(
            rawInput: "咖啡 35", recorded: recorded,
            candidates: [tx("咖啡 35", 60), recorded]
        )
        XCTAssertNotNil(suspect)
        XCTAssertEqual(suspect?.amountMinor, 3_500)
    }

    func testDifferentUtteranceIsNotSuspected() {
        let recorded = tx("咖啡 35", 0)
        XCTAssertNil(DuplicateDetector.suspectedDuplicate(
            rawInput: "咖啡 35", recorded: recorded,
            candidates: [tx("午饭 35", 60)]
        ))
    }

    /// 超出窗口（>24h）不算疑似——那更可能是另一天真的又买了一次。
    func testOutsideWindowIsNotSuspected() {
        let recorded = tx("咖啡 35", 0)
        XCTAssertNil(DuplicateDetector.suspectedDuplicate(
            rawInput: "咖啡 35", recorded: recorded,
            candidates: [tx("咖啡 35", 60 * 30)]
        ))
    }

    /// 空白/大小写差异不应影响判定。
    func testWhitespaceAndCaseAreNormalized() {
        let recorded = tx("Coffee 35", 0)
        XCTAssertNotNil(DuplicateDetector.suspectedDuplicate(
            rawInput: "  coffee 35 ", recorded: recorded,
            candidates: [tx("coffee  35", 10)]
        ))
    }

    /// 空原话（例如导入）不参与疑似判定，避免噪声。
    func testEmptyRawInputNeverSuspected() {
        let recorded = tx("", 0)
        XCTAssertNil(DuplicateDetector.suspectedDuplicate(
            rawInput: "", recorded: recorded, candidates: [tx("", 10)]
        ))
    }
}
