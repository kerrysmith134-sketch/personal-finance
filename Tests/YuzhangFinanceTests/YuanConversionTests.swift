import XCTest
@testable import YuzhangShared

/// **元 → 分绝不能 trap**（TDD）。
///
/// `Int64(someDouble)` 在超出可表示范围时**直接让进程崩溃**，
/// 而这个坑在本项目里反复出现 4 次以上（另有静态检查
/// `testNoRawInt64ConversionFromDouble` 禁止再写裸转换）。
///
/// 最后两处漏修尤其危险，因为它们处理的是**模型自由文本**与 **OCR 原始输出**：
/// 提示注入可以让模型输出 25 位数字，OCR 会把长编号读成带小数的数。
final class YuanConversionTests: XCTestCase {

    func testOrdinaryAmounts() {
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 0), 0)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 12.6), 1_260)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 128.60), 12_860)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 4_800), 480_000)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 0.01), 1)
    }

    /// 四舍五入到分（浮点误差不能把 12.6 变成 1259）。
    func testRoundsToTheNearestCent() {
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 12.605), 1_261)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 12.604), 1_260)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: 0.1 + 0.2), 30)
    }

    func testNegativeAmountsAreRepresentable() {
        XCTAssertEqual(YuanConversion.minorUnits(fromYuan: -12.6), -1_260)
    }

    // MARK: **核心：绝不 trap**

    /// 巨大的整数（提示注入的典型载荷）→ nil，**不是崩溃**。
    ///
    /// 这正是 `ReceiptInterpreter.freeTextCitesUnstatedNumber` 的真实输入形态：
    /// 模型自由文本里出现 25 位数字。此前那里直接 `Int64((value * 100).rounded())`。
    func testHugeIntegerDoesNotTrap() {
        XCTAssertNil(YuanConversion.minorUnits(fromYuan: 1e26))
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: "99999999999999999999999999"))
        XCTAssertNil(YuanConversion.minorUnits(fromYuan: 1e13))
        XCTAssertNotNil(YuanConversion.minorUnits(fromYuan: 1e12), "上限本身应当仍可用")
    }

    /// 非有限值（NaN / ±inf）→ nil。
    ///
    /// `Double("inf")`、`Double("nan")` 都能解析成功，所以文本里出现这类字样
    /// 也会走到转换这一步。
    func testNonFiniteValuesDoNotTrap() {
        XCTAssertNil(YuanConversion.minorUnits(fromYuan: .nan))
        XCTAssertNil(YuanConversion.minorUnits(fromYuan: .infinity))
        XCTAssertNil(YuanConversion.minorUnits(fromYuan: -.infinity))
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: "inf"))
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: "nan"))
    }

    /// 超长小数（OCR 把长编号读成小数）→ nil。
    func testHugeDecimalFromOCRDoesNotTrap() {
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: "12345678901234567.89"))
    }

    func testTextParsing() {
        XCTAssertEqual(YuanConversion.minorUnits(fromYuanText: "1,234.56"), 123_456)
        XCTAssertEqual(YuanConversion.minorUnits(fromYuanText: "68"), 6_800)
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: "abc"))
        XCTAssertNil(YuanConversion.minorUnits(fromYuanText: ""))
    }

    /// 量级上限必须先于"精确上界"生效（否则 1e12 元 = 1e14 分仍会被放行）。
    func testMagnitudeLimitIsTheBindingConstraint() {
        XCTAssertNil(YuanConversion.minorUnits(fromYuan: 9_007_199_254_740_993))
        XCTAssertLessThan(YuanConversion.maxYuan, YuanConversion.exactIntegerBound)
    }
}
