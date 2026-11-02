import XCTest
import YuzhangShared

/// 元/主币值 → 最小单位：这是**所有金额进入账本前的最后一道换算**。
/// 前提只有一条：非法输入返回 nil，**绝不 trap**（崩溃比拒绝更糟）。
final class YuanConversionScaleTests: XCTestCase {

    // 第 7 轮：scale 语义 —— 输入按"主币单位"给，按币种精度换算。
    func testScaleConvertsCorrectly() {
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 12.34, scale: 2), 1_234)
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 500, scale: 0), 500)
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 1.234, scale: 3), 1_234)
    }

    // 第 8 轮：多一位小数按四舍五入（不是截断）。
    func testRoundsHalfUpRatherThanTruncating() {
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 12.345, scale: 2), 1_235)
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 0.5, scale: 0), 1)
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 0.4, scale: 0), 0)
    }

    // 第 9 轮：量级过大 → nil（不许溢出成错数）。
    //
    // 注意边界在哪：1e12 元 × 10³ = 1e15 仍在 Int64 且仍在 Double 的精确整数界（2^53≈9e15）内，
    // 所以**不该**被拒绝（这是正常的极大金额，不是噪声）。真正越界的是更大的 scale，
    // 或超过 maxYuan 的输入。
    func testOverflowingMagnitudeReturnsNil() {
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 1e12, scale: 3), 1_000_000_000_000_000)
        XCTAssertNil(YuanConversion.minorUnits(fromValue: 1e12, scale: 10), "超出 Double 精确整数界 → 拒绝")
        XCTAssertNil(YuanConversion.minorUnits(fromValue: 1e13, scale: 2), "超出 maxYuan 的输入视为噪声")
    }

    // 第 10 轮：非有限值 → nil。
    func testNonFiniteReturnsNil() {
        XCTAssertNil(YuanConversion.minorUnits(fromValue: .nan, scale: 2))
        XCTAssertNil(YuanConversion.minorUnits(fromValue: .infinity, scale: 2))
        XCTAssertNil(YuanConversion.minorUnits(fromValue: -.infinity, scale: 2))
    }

    // 第 11 轮：全角数字是 OCR/输入的常见噪声，不能被当成金额。
    func testFullWidthDigitsAreRejected() {
        XCTAssertNil(YuanConversion.minorUnits(fromText: "１２３４", scale: 2))
        XCTAssertNil(YuanConversion.minorUnits(fromText: "１.５", scale: 2))
    }

    // 第 12 轮：负数 scale 视为 0（调用方可能传错，不该崩也不该放大 100 倍）。
    func testNegativeScaleTreatedAsZero() {
        XCTAssertEqual(YuanConversion.minorUnits(fromValue: 42, scale: -3), 42)
    }
}
