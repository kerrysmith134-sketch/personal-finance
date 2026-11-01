import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangProduct

/// 币种目录搜索与位置推荐（U4）。
///
/// 用户需求："根据位置检测并自动匹配货币，但应该支持修改……货币很多的时候
/// 就用搜索的关键词，国家和币种等来匹配。"
final class CurrencyPickerTests: XCTestCase {

    // MARK: ① 搜索匹配

    func testSearchByChineseName() {
        let results = CurrencyCatalog.search("日元")
        XCTAssertEqual(results.first?.code, .jpy)
    }

    func testSearchByEnglishName() {
        let results = CurrencyCatalog.search("japan")
        XCTAssertEqual(results.first?.code, .jpy)
    }

    func testSearchByISOCode() {
        let results = CurrencyCatalog.search("JPY")
        XCTAssertEqual(results.first?.code, .jpy)
    }

    func testSearchByCountry() {
        let results = CurrencyCatalog.search("日本")
        XCTAssertEqual(results.first?.code, .jpy)
    }

    func testSearchByCountryPrefix() {
        let results = CurrencyCatalog.search("泰")
        XCTAssertEqual(results.first?.code, CurrencyCode(unchecked: "THB"))
    }

    func testSearchEmptyQueryReturnsAll() {
        let results = CurrencyCatalog.search("")
        XCTAssertEqual(results.count, CurrencyCatalog.options.count)
    }

    func testSearchNoMatchReturnsEmpty() {
        let results = CurrencyCatalog.search("zzzz")
        XCTAssertTrue(results.isEmpty)
    }

    // MARK: ② 位置推荐

    func testRegionCodeMatchesCurrency() {
        XCTAssertEqual(CurrencyCatalog.option(forRegion: "JP")?.code, .jpy)
        XCTAssertEqual(CurrencyCatalog.option(forRegion: "jp")?.code, .jpy, "小写区域码也匹配")
        XCTAssertEqual(CurrencyCatalog.option(forRegion: "CN")?.code, .cny)
        XCTAssertEqual(CurrencyCatalog.option(forRegion: "XX"), nil, "未知区域码返回 nil")
    }
}
