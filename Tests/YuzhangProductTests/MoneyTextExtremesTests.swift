import XCTest
import YuzhangShared

/// 第 3 轮 TDD：金额呈现的**极端值与近似档**。
///
/// 线索：近似档的实现是「四舍五入到百元」。百元是一把很粗的尺子：
/// 对 ¥49 这种小额，它会把信息**全部抹掉**（→ ¥0）。而"禁假精确"要求的是
/// "别给假精度"，不是"别给信息"。所以小额近似必须仍然可读。
final class MoneyTextExtremesTests: XCTestCase {

    // MARK: 近似档：不能把小额抹成 0

    /// ¥49 的近似值不能是 ¥0（否则界面上会出现"固定支出 约 ¥0"这种让人以为坏了的文案）。
    func testApproximateDoesNotEraseSmallAmounts() {
        for minor in [1, 50, 4_900, 9_999] {
            let text = MoneyText.format(minor: Int64(minor), approximate: true)
            XCTAssertNotEqual(text, "¥0", "\(minor) 分的近似值不该是 ¥0")
        }
    }

    /// 小额近似应当仍然**看得出量级**：¥49 要能读成几十元，而不是 0 或 100。
    func testApproximateKeepsOrderOfMagnitudeForSmallAmounts() {
        XCTAssertEqual(MoneyText.format(minor: 4_900, approximate: true), "¥49")
        XCTAssertEqual(MoneyText.format(minor: 1_250, approximate: true), "¥13")   // 两位有效数字
        XCTAssertEqual(MoneyText.format(minor: 99, approximate: true), "¥0.99")    // 不到一元就不缩精度
    }

    /// 大额仍然走"粗一档"，不然改动会丢掉既有的"禁假精确"意图。
    func testApproximateStaysCoarseForLargeAmounts() {
        XCTAssertEqual(MoneyText.format(minor: 1_206_274, approximate: true), "¥12,100")   // 既有口径：整到百元
        XCTAssertEqual(MoneyText.format(minor: 1_580_162, approximate: true), "¥15,800")
    }

    /// 零与一分：0 就是 0；1 分的近似值不能变成 0（那会让人以为没花过钱）。
    func testZeroAndMinimumAmounts() {
        XCTAssertEqual(MoneyText.format(minor: 0), "¥0")
        XCTAssertEqual(MoneyText.format(minor: 0, approximate: true), "¥0")
        XCTAssertEqual(MoneyText.format(minor: 1), "¥0.01")
        XCTAssertNotEqual(MoneyText.format(minor: 1, approximate: true), "¥0")
    }

    // MARK: 符号与千分位

    func testSignAlwaysPrecedesSymbol() {
        XCTAssertEqual(MoneyText.format(minor: -1_500), "-¥15")
        XCTAssertEqual(MoneyText.format(minor: -1_234_567), "-¥12,345.67")
        XCTAssertTrue(MoneyText.format(minor: -1_500, approximate: true).hasPrefix("-¥"))
    }

    func testThousandsGroupingBoundaries() {
        XCTAssertEqual(MoneyText.format(minor: 99_900), "¥999")
        XCTAssertEqual(MoneyText.format(minor: 100_000), "¥1,000")
        XCTAssertEqual(MoneyText.format(minor: 99_999_900), "¥999,999")
        XCTAssertEqual(MoneyText.format(minor: 100_000_000), "¥1,000,000")
    }

    /// 分要补零（¥1.05 不能写成 ¥1.5）。
    func testCentsArePadded() {
        XCTAssertEqual(MoneyText.format(minor: 105), "¥1.05")
        XCTAssertEqual(MoneyText.format(minor: 150), "¥1.50")
        XCTAssertEqual(MoneyText.format(minor: 10_005), "¥100.05")
    }

    /// 极大值：Int64 上限附近不能崩、不能出现科学计数法或负数溢出。
    func testExtremeMagnitudesDoNotCrashOrUseScientificNotation() {
        let huge = Int64.max / 100 * 100        // 人民币元级别的极大值
        let text = MoneyText.format(minor: huge)
        XCTAssertFalse(text.contains("e"), "不该出现科学计数法：\(text)")
        XCTAssertFalse(text.contains("inf"), text)
        XCTAssertTrue(text.hasPrefix("¥"))
        let negative = MoneyText.format(minor: -huge)
        XCTAssertTrue(negative.hasPrefix("-¥"))
    }

    // MARK: 币种

    func testCurrencyCodeFormatting() {
        XCTAssertEqual(MoneyText.format(minor: 4_900, currencyCode: "CNY"), "¥49")
        XCTAssertEqual(MoneyText.format(minor: 4_900, currencyCode: "USD"), "USD 49")
        // 非本位币的近似档同样不该抹成 0
        XCTAssertNotEqual(MoneyText.format(minor: 4_900, currencyCode: "USD"), "USD 0")
    }
}
