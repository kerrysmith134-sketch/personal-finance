import XCTest
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangProduct

/// 小票**条目抽取**的硬边界（TDD 轮次 21–26）。
///
/// 真实小票的失败模式几乎都在这里：数量列、规格、折扣行、重复行、
/// 以及"看起来像商品其实不是"的行。每一条都对应一个真实的票面形态。
final class ReceiptLineItemTests: XCTestCase {

    // 轮次 21 · 数量列（`2 x 3.50` 形态）

    /// 常见排法：`品名 数量x单价 小计`。**小计才是金额**，数量与单价不是。
    func testQuantityTimesUnitPriceUsesSubtotalNotQuantity() {
        let items = ReceiptOCR.lineItems(in: ["可乐 2x3.50 7.00", "薯片 1x12.00 12.00"])
        XCTAssertEqual(items.count, 2)
        // 金额应是小计（7.00 / 12.00），不是数量 2 也不是单价 3.50
        XCTAssertEqual(items.map(\.amountMinor).sorted(), [700, 1200])
    }

    /// 品名里不该混进数量与单价（界面上要显示"可乐"，不是"可乐 2x3.50"）。
    func testQuantityAndUnitPriceAreStrippedFromTheName() {
        let items = ReceiptOCR.lineItems(in: ["可乐 2x3.50 7.00"])
        XCTAssertEqual(items.first?.name, "可乐")
    }

    /// 规格单位（ml/克/包）不是品名的一部分。
    func testSpecificationUnitsAreStrippedFromName() {
        let items = ReceiptOCR.lineItems(in: ["可口可乐 500ml 3.50"])
        XCTAssertEqual(items.first?.name, "可口可乐")
    }

    // 轮次 22 · 折扣行与重复行

    /// 折扣行不能被当成商品加进去（会让合计虚高）。
    func testDiscountLinesAreNotItems() {
        let items = ReceiptOCR.lineItems(in: [
            "薯片 12.00", "优惠 -2.00", "合计 10.00",
        ])
        XCTAssertEqual(items.count, 1, "折扣行不该算商品：\(items.map(\.name))")
        XCTAssertEqual(items.first?.amountMinor, 1_200)
    }

    /// 完全相同的两行是**两件商品**，各自都要算（不能去重）。
    func testIdenticalLinesEachCount() {
        let items = ReceiptOCR.lineItems(in: ["矿泉水 2.00", "矿泉水 2.00"])
        XCTAssertEqual(items.count, 2, "同样的两行是两件，不该被去重")
        XCTAssertEqual(items.reduce(0) { $0 + $1.amountMinor }, 400)
    }

    // 轮次 23 · 名称抽取的边界

    /// 纯数字行不是商品（编号/条码/数量）。
    func testPureNumericLinesAreNotItems() {
        let items = ReceiptOCR.lineItems(in: ["6901234567890", "3", "12.00"])
        XCTAssertTrue(items.isEmpty, "纯数字行不该算商品：\(items.map(\.name))")
    }

    /// 中文品名 + 小数点金额 → 能抽出来。
    func testChineseNameWithDecimalAmountIsExtracted() {
        let items = ReceiptOCR.lineItems(in: ["五花肉 28.50"])
        XCTAssertEqual(items.first?.name, "五花肉")
        XCTAssertEqual(items.first?.amountMinor, 2_850)
    }

    // 轮次 24 · 条目与求和的**一致性**（两条路径必须同源）

    /// `lineItems` 的金额合计必须与 `itemizedSum` 完全一致——
    /// 它们共用同一套判定，一旦漂移就会出现"明细和合计对不上"这种最难查的 bug。
    func testLineItemsTotalAlwaysMatchesItemizedSum() {
        let samples: [[String]] = [
            ["薯片 12.00", "可乐 8.00", "合计 20.00"],
            ["可乐 2x3.50 7.00", "炒锅 80.00"],
            ["菜名", "38.00", "米饭 3.00", "合计 41.00"],
            ["五花肉 28.50", "优惠 -3.00", "实付 25.50"],
            [],
        ]
        for lines in samples {
            let items = ReceiptOCR.lineItems(in: lines)
            let sum = ReceiptOCR.itemizedSum(in: lines)
            XCTAssertEqual(items.reduce(0) { $0 + $1.amountMinor }, sum.sumMinor,
                           "两条路径必须同源：\(lines)")
            XCTAssertEqual(items.count, sum.lineCount, "条数也要一致：\(lines)")
        }
    }

    // 轮次 25 · 空/异常输入

    func testEmptyAndGarbageInputYieldNoItems() {
        XCTAssertTrue(ReceiptOCR.lineItems(in: []).isEmpty)
        XCTAssertTrue(ReceiptOCR.lineItems(in: ["", "   ", "\n"]).isEmpty)
        XCTAssertTrue(ReceiptOCR.lineItems(in: ["谢谢惠顾", "欢迎再次光临"]).isEmpty)
    }

    // 轮次 26 · 票种判定（它终于驱动行为了）

    func testReceiptKindDetection() {
        XCTAssertEqual(ReceiptOCR.receiptKind(in: ["餐厅", "宫保鸡丁 38.00", "合计 38.00"]), .dining)
        XCTAssertEqual(ReceiptOCR.receiptKind(in: ["超市", "薯片 12.00", "合计 12.00"]), .retail)
    }
}
