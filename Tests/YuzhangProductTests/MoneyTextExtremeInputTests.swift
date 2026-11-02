import XCTest
import YuzhangShared

/// MoneyText 的极端输入：金额来自 OCR/导入/模型输出，**任何 Int64 都可能出现**。
/// 主诉求只有一条：**不许崩**（崩溃比显示错更糟），并且尽量如实。
final class MoneyTextExtremeInputTests: XCTestCase {

    // 第 1 轮：Int64.min 的取负会溢出。
    // `format(minor:)` 用 `-minor` 取绝对值，Int64.min 取负在 Swift 里直接 trap。
    func testInt64MinDoesNotCrash() {
        let text = MoneyText.format(minor: Int64.min)
        XCTAssertFalse(text.isEmpty)
        XCTAssertTrue(text.hasPrefix("-"), "负数必须带负号：\(text)")
    }

    // 第 2 轮：带币种的渲染同样不许崩。
    func testInt64MinWithCurrencyDoesNotCrash() {
        let text = MoneyText.format(minor: Int64.min, currencyCode: "USD")
        XCTAssertTrue(text.hasPrefix("-"), "负号在最前：\(text)")
        XCTAssertTrue(text.contains("USD"), "币种不能丢：\(text)")
    }

    // 第 3 轮：Int64.max 走正常路径（不能因为"防溢出"把正常值也改坏）。
    func testInt64MaxRenders() {
        let text = MoneyText.format(minor: Int64.max)
        XCTAssertFalse(text.isEmpty)
        XCTAssertFalse(text.hasPrefix("-"))
    }

    // 第 4 轮：无小数币种的负值：符号在币种前，且不残留 ¥。
    func testNegativeZeroDecimalCurrency() {
        XCTAssertEqual(
            MoneyText.format(minor: -150_000, currencyCode: "JPY", minorUnitScale: 0),
            "-JPY 150,000"
        )
    }

    // 第 5 轮：三位小数币种的极小值（1 个最小单位 = 0.001）。
    func testThreeDecimalTinyAmount() {
        XCTAssertEqual(
            MoneyText.format(minor: 1, currencyCode: "KWD", minorUnitScale: 3),
            "KWD 0.001"
        )
    }

    // 第 6 轮：近似档不许把小额抹成 0（"约 ¥0"看起来像坏了）。
    func testApproximateKeepsInformationForSmallAmounts() {
        let text = MoneyText.format(minor: 4_900, approximate: true)
        XCTAssertNotEqual(text, "¥0", "¥49 的近似值不该变成 0")
        XCTAssertTrue(text.contains("49") || text.contains("50"), "应保留两位有效数字：\(text)")
    }
}
