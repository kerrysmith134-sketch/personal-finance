import XCTest
import YuzhangDomain
import YuzhangProduct

/// 币种目录：搜索与中文名是"位置推荐 + 手动修改"这条 UX 的地基。
/// 它只能在**已知**币种上给答案，未知币种不许编名字。
final class CurrencyCatalogNameTests: XCTestCase {

    // 第 29 轮：已知币种给中文名，未知返回 nil。
    func testChineseNameForKnownAndUnknownCodes() {
        XCTAssertEqual(CurrencyCatalog.chineseName(for: .jpy), "日元")
        XCTAssertEqual(CurrencyCatalog.chineseName(for: .usd), "美元")
        XCTAssertEqual(CurrencyCatalog.chineseName(for: .cny), "人民币")
        XCTAssertNil(CurrencyCatalog.chineseName(for: CurrencyCode(unchecked: "XYZ")))
    }

    // 第 31 轮：按区域码推荐时，大小写不该影响结果（设备可能给 "jp"）。
    func testRegionLookupIsCaseInsensitive() {
        XCTAssertEqual(CurrencyCatalog.option(forRegion: "jp")?.code, .jpy)
        XCTAssertEqual(CurrencyCatalog.option(forRegion: "JP")?.code, .jpy)
        XCTAssertNil(CurrencyCatalog.option(forRegion: "ZZ"))
    }

    // 第 32 轮：搜索必须能同时命中中文名、英文国家名与 ISO 前缀（用户三种习惯都有）。
    func testSearchHitsChineseEnglishAndISOPrefix() {
        XCTAssertEqual(CurrencyCatalog.search("日元").first?.code, .jpy)
        XCTAssertEqual(CurrencyCatalog.search("japan").first?.code, .jpy)
        XCTAssertEqual(CurrencyCatalog.search("JPY").first?.code, .jpy)
        XCTAssertEqual(CurrencyCatalog.search("jpy").first?.code, .jpy, "ISO 码大小写不敏感")
    }

    // 第 33 轮：空查询返回全部（列表页默认态），无匹配返回空（不是返回全部）。
    func testEmptyQueryReturnsAllButNoMatchReturnsNone() {
        XCTAssertEqual(CurrencyCatalog.search("   ").count, CurrencyCatalog.options.count)
        XCTAssertTrue(CurrencyCatalog.search("qqqq").isEmpty)
    }
}
