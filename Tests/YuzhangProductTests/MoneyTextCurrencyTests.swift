import XCTest
import YuzhangShared

/// 币种展示：**同一笔钱在问答卡、证据链、列表里必须写成一样**。
///
/// 缺陷来源：证据链上写的是「CNY 88.00」（自己又写了一份 NumberFormatter），
/// 而卡片标题是「¥88」——同一笔钱两种写法，用户没法把两行对上。
final class MoneyTextCurrencyTests: XCTestCase {
    func testDomesticCurrencyUsesYenSign() {
        XCTAssertEqual(MoneyText.format(minor: 8_800, currencyCode: "CNY"), "¥88")
        XCTAssertEqual(MoneyText.format(minor: 16_910, currencyCode: "CNY"), "¥169.10")
    }

    func testForeignCurrencyUsesISOCodePrefix() {
        XCTAssertEqual(MoneyText.format(minor: 1_234, currencyCode: "USD"), "USD 12.34")
        XCTAssertEqual(MoneyText.format(minor: 100_000, currencyCode: "JPY"), "JPY 1,000")
        XCTAssertEqual(MoneyText.format(minor: 5_000, currencyCode: "eur"), "EUR 50")
    }

    /// 负号要在币种**之前**（-USD 12.34），而且不能把 ¥ 残留下来。
    func testNegativeSignPrecedesCurrency() {
        XCTAssertEqual(MoneyText.format(minor: -1_234, currencyCode: "USD"), "-USD 12.34")
        XCTAssertEqual(MoneyText.format(minor: -1_234, currencyCode: "CNY"), "-¥12.34")
    }

    /// 旧数据可能没有币种（空码）——不能渲染成 " 12.34"。
    func testEmptyCurrencyFallsBackToDomestic() {
        XCTAssertEqual(MoneyText.format(minor: 1_234, currencyCode: ""), "¥12.34")
    }

    /// 千分位与非整元的分支都要走同一套（不要出现 "USD 1234.5"）。
    func testGroupingAndCentsArePreserved() {
        XCTAssertEqual(MoneyText.format(minor: 123_456_789, currencyCode: "USD"), "USD 1,234,567.89")
        XCTAssertEqual(MoneyText.format(minor: 123_456_789, currencyCode: "CNY"), "¥1,234,567.89")
    }
}
