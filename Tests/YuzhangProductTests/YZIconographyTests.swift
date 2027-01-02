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

    /// 功能 glyph 登记表（docs/47 §8.4）：每项都有非空符号名、互不重复，且覆盖常用入口。
    func testGlyphCatalogIsCompleteAndUnique() {
        let glyphs = YZGlyph.allCases
        XCTAssertGreaterThanOrEqual(glyphs.count, 100, "迁移后的 glyph 登记表不应缩水")
        for glyph in glyphs {
            XCTAssertFalse(glyph.symbol.isEmpty, "\(glyph.rawValue) 缺 symbol")
            XCTAssertEqual(glyph.symbol, glyph.rawValue, "glyph 的 symbol 就是登记名")
        }
        let names = glyphs.map(\.rawValue)
        XCTAssertEqual(names.count, Set(names).count, "glyph 登记表不能有重复符号")
        // 常见入口必须在表里（改名/删项会立刻红）
        XCTAssertEqual(YZGlyph.chevronRight.symbol, "chevron.right")
        XCTAssertEqual(YZGlyph.sparkles.symbol, "sparkles")
        XCTAssertEqual(YZGlyph.repeatSymbol.symbol, "repeat")
    }

    /// 图标目录预览（docs/47 §8.4）：字号阶覆盖 16/20/24/28pt，语义与功能两套目录都齐。
    func testIconCatalogPreviewCoversBothVocabularies() {
        XCTAssertEqual(YZIconCatalogPreview.sampleSizes, [16, 20, 24, 28])
        XCTAssertGreaterThanOrEqual(YZIconName.allCases.count, 40)
        XCTAssertGreaterThanOrEqual(YZGlyph.allCases.count, 100)
    }
}
