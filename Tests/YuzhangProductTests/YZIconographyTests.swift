import XCTest
@testable import YuzhangProduct

@MainActor
final class YZIconographyTests: XCTestCase {
    func testEverySemanticIconHasStableSymbolFallbackAndLabel() {
        for icon in YZIconName.allCases {
            XCTAssertFalse(icon.symbol.isEmpty, "\(icon.rawValue) symbol must not be empty")
            XCTAssertFalse(icon.fallbackSymbol.isEmpty, "\(icon.rawValue) fallback must not be empty")
            XCTAssertFalse(icon.accessibilityLabel.isEmpty, "\(icon.rawValue) label must not be empty")
            XCTAssertFalse(icon.resolvedSymbol.isEmpty, "\(icon.rawValue) resolved symbol must not be empty")
        }
    }

    func testSemanticIconKeysAreUnique() {
        let keys = YZIconName.allCases.map(\.rawValue)
        XCTAssertEqual(keys.count, Set(keys).count)
    }

    func testCriticalActionAndTrustSemanticsRemainDistinct() {
        XCTAssertNotEqual(YZIconName.approve.symbol, YZIconName.verify.symbol)
        XCTAssertNotEqual(YZIconName.execute.symbol, YZIconName.approve.symbol)
        XCTAssertNotEqual(YZIconName.failed.symbol, YZIconName.expired.symbol)
        XCTAssertNotEqual(YZIconName.healthy.symbol, YZIconName.risk.symbol)
        XCTAssertNotEqual(YZIconName.neutral.symbol, YZIconName.unknown.symbol)
    }
}
