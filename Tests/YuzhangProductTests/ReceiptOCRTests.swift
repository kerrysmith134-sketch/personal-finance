import XCTest
import Foundation
import YuzhangFinance
import YuzhangDomain
@testable import YuzhangProduct

/// 票据识别端到端：真实小票图片 → 设备端 OCR → 合计算行 → 金额解析。
/// 用真实渲染的中文小票图片跑，而不是 mock 文本——这样 OCR 质量本身也在被测。
final class ReceiptOCRTests: XCTestCase {
    /// 测试用小票图片路径（由 scripts/make-receipt-fixture.py 生成，或首次运行时现生成）。
    private var fixtureURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "yz_receipt_fixture.png")
    }

    override func setUpWithError() throws {
        guard FileManager.default.fileExists(atPath: fixtureURL.path) else {
            throw XCTSkip("缺少小票测试图（\(fixtureURL.path)），跳过 OCR 集成测试")
        }
    }

    func testRecognizesChineseReceiptAndExtractsTotal() async throws {
        let data = try Data(contentsOf: fixtureURL)
        let ocr = try await ReceiptOCR.recognize(imageData: data)
        XCTAssertFalse(ocr.lines.isEmpty, "应识别出文本行")

        let joined = ocr.text.replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(joined.contains("合计"), "应识别出「合计」关键字；实际文本：\n\(ocr.text)")
        XCTAssertTrue(joined.contains("45"), "应识别出金额 45；实际文本：\n\(ocr.text)")

        let totalLine = try XCTUnwrap(ReceiptOCR.likelyTotalLine(in: ocr.lines), "应定位到合计行")
        XCTAssertTrue(totalLine.contains("45"), "合计行应含金额：\(totalLine)")

        // 关键闭环：把合计行交给记账解析器，金额必须被正确抽出
        let parsed = ChineseRuleParser.parse(totalLine)
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 4_500,
                       "合计行「\(totalLine)」应解析出 ¥45.00")
    }

    /// 商户名也应从票据里被读到（用户确认后即成为学习映射的输入）。
    func testRecognizesMerchantName() async throws {
        let data = try Data(contentsOf: fixtureURL)
        let ocr = try await ReceiptOCR.recognize(imageData: data)
        let joined = ocr.text.replacingOccurrences(of: " ", with: "")
        XCTAssertTrue(joined.contains("星巴克"), "应识别出商户名；实际：\n\(ocr.text)")
    }

    func testUndecodableImageThrows() async {
        do {
            _ = try await ReceiptOCR.recognize(imageData: Data([0x00, 0x01, 0x02]))
            XCTFail("非图片数据必须抛错，而不是返回空结果")
        } catch {
            XCTAssertTrue(error is ReceiptOCR.OCRError)
        }
    }

    /// 金额依据行的定位：**支付行优先于合计**（实付才是真正花掉的钱），
    /// 且不会命中"合计"这种无金额的标题行。
    func testLikelyTotalLinePreference() {
        let lines = ["星巴克咖啡", "合计", "合计 45.00", "微信支付 45.00"]
        XCTAssertEqual(ReceiptOCR.likelyTotalLine(in: lines), "微信支付 45.00")
    }
}

// MARK: 分类图标覆盖（不允许分类落到灰色占位）

extension ReceiptOCRTests {
    /// 每个预置分类都必须有专属图标——收入类缺映射会全部显示成灰色气泡（真实缺陷）。
    func testEveryPresetCategoryHasDistinctVisual() {
        let expense = ["餐饮", "咖啡饮品", "外卖", "交通", "加油", "购物", "日用", "服饰", "数码",
                       "娱乐", "旅行", "医疗", "教育", "住房", "通讯", "订阅", "人情", "宠物", "运动", "其他"]
        let income = ["工资", "奖金", "报销", "红包", "退款", "理财收益", "其他收入"]
        let placeholder = "ellipsis.circle.fill"
        for name in expense + income {
            let symbol = CategoryVisuals.visual(for: name).symbol
            XCTAssertFalse(symbol.isEmpty, "\(name) 缺图标")
            if name != "其他" {   // 「其他」本身就用省略号，允许
                XCTAssertNotEqual(symbol, placeholder, "\(name) 落到了灰色占位图标")
            }
        }
        // 收入与支出应能一眼区分色调（抽查代表性分类）
        XCTAssertEqual(CategoryVisuals.visual(for: "工资").tint, .green)
        XCTAssertEqual(CategoryVisuals.visual(for: "餐饮").tint, .orange)
    }
}

// MARK: 金额抽取（分层：实付 > 合计 > 小计）+ 防误取

extension ReceiptOCRTests {
    func testPrefersPaidLineOverSum() {
        let total = ReceiptOCR.extractTotal(in: ["星巴克咖啡", "小计 32.00", "合计 32.00", "微信支付 32.00"])
        XCTAssertEqual(total?.amountMinor, 3_200)
        XCTAssertEqual(total?.keyword, "微信支付")
        XCTAssertEqual(total?.confidence, .high)
    }

    /// 真实小票常见：原价 / 优惠 / 实付三者并存，取错层级就会把原价当消费额。
    func testHandlesOriginalPriceAndDiscount() {
        let total = ReceiptOCR.extractTotal(in: ["原价 50.00", "优惠 -5.00", "实付 45.00"])
        XCTAssertEqual(total?.amountMinor, 4_500, "应取实付 45，而不是原价 50")
        XCTAssertEqual(total?.confidence, .high)
    }

    /// 合并到同一行（OCR 行重建后可能）→ 取关键词之后的数字。
    func testMergedRowWithSeveralNumbers() {
        let total = ReceiptOCR.extractTotal(in: ["合计 50.00 优惠 5.00 实付 45.00"])
        XCTAssertEqual(total?.amountMinor, 4_500)
    }

    func testSumBeatsSubtotal() {
        let total = ReceiptOCR.extractTotal(in: ["小计 50.00", "合计 45.00"])
        XCTAssertEqual(total?.amountMinor, 4_500)
        XCTAssertEqual(total?.keyword, "合计")
    }

    /// 实付与合计不一致 → 按实付取值，但标注中等置信并提示核对。
    func testMismatchIsFlagged() {
        let total = ReceiptOCR.extractTotal(in: ["合计 50.00", "实付 45.00"])
        XCTAssertEqual(total?.amountMinor, 4_500)
        XCTAssertTrue(total?.mismatch == true)
        XCTAssertEqual(total?.confidence, .medium)
    }

    func testSubtotalOnlyIsLowConfidence() {
        let total = ReceiptOCR.extractTotal(in: ["小计 32.00"])
        XCTAssertEqual(total?.amountMinor, 3_200)
        XCTAssertEqual(total?.confidence, .low)
    }

    /// 日期/时间与长数字串（订单号）不是金额。
    func testIgnoresDatesAndOrderNumbers() {
        let total = ReceiptOCR.extractTotal(in: ["订单号 20261010123456", "2026-10-10 09:12", "合计 45.00"])
        XCTAssertEqual(total?.amountMinor, 4_500, "只认合计行的 45.00")
    }

    /// 没有合计关键词时**不返回 nil**（旧行为会让调用方退回"取第一个数字"，
    /// 正是真机上把第一道菜价当总价的根因）。
    /// 现在的取值是明细行之和（比"取最大项"更接近真值：总价 = 各行之和）。
    func testNoKeywordFallsBackToItemizedSum() {
        let total = ReceiptOCR.extractTotal(in: ["拿铁 32.00", "燕麦曲奇 18.00"])
        XCTAssertEqual(total?.amountMinor, 5_000, "无合计行时按明细求和（32+18）")
        XCTAssertEqual(total?.keyword, "明细求和")
        XCTAssertEqual(total?.confidence, .low)
        XCTAssertTrue(total?.mismatch == true, "兜底结果必须标记为需核对")
    }

    /// 真机回归用的整张小票：应取到 45.00（此前会取错）。
    func testRealisticReceiptText() {
        let lines = ["星巴克咖啡 建国路店", "拿铁 大杯 32.00", "燕麦曲奇 18.00", "优惠券 -5.00",
                     "合计 45.00", "微信支付 45.00", "2026-10-10 09:12"]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 4_500)
        XCTAssertFalse(total?.mismatch == true)
    }
}

// MARK: 用户真机案例回归（10 道菜的小票）

extension ReceiptOCRTests {
    private var tenDishURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "yz_receipt_ten_dish.png")
    }
    private var noTotalURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "yz_receipt_no_total.png")
    }

    /// 用户报告：「一个小票包括我点的 10 个菜，每个菜不同的单价，现在只识别了第一个」
    /// 端到端从图片跑：10 道菜、合计行用"小字标签 + 大字号金额"（考验行合并），
    /// 结果必须是总额 260.00，而不是第一道菜的 38.00。
    func testTenDishReceiptEndToEndGetsTotal() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: tenDishURL.path),
                          "缺少 10 菜小票测试图（跑 scripts/make-receipt-fixture.py 生成）")
        let data = try Data(contentsOf: tenDishURL)
        let ocr = try await ReceiptOCR.recognize(imageData: data)
        let total = try XCTUnwrap(ReceiptOCR.extractTotal(in: ocr.lines),
                                 "应抽出金额；识别原文：\n\(ocr.text)")
        XCTAssertEqual(total.amountMinor, 26_000, "10 道菜合计 260.00，实际：\(total.line)")
    }

    /// 整张票没有合计关键字时，也不能退化成"第一道菜"。
    func testTenDishReceiptWithoutAnyTotalKeywordEndToEndGetsTotal() async throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: noTotalURL.path),
                          "缺少无合计小票测试图（跑 scripts/make-receipt-fixture.py 生成）")
        let data = try Data(contentsOf: noTotalURL)
        let ocr = try await ReceiptOCR.recognize(imageData: data)
        let total = try XCTUnwrap(ReceiptOCR.extractTotal(in: ocr.lines),
                                 "应抽出金额；识别原文：\n\(ocr.text)")
        XCTAssertEqual(total.amountMinor, 26_000, "明细求和也应为 260.00，实际：\(total.line)")
        XCTAssertNotEqual(total.amountMinor, 3_800, "绝不能再取第一道菜的单价")
    }
}

// MARK: 兜底取数（真实小票：10 道菜、OCR 没读出"合计"）

extension ReceiptOCRTests {
    /// 用户真机案例（原报告的核心问题）：一张有 10 道菜、单价各不相同的票，
    /// OCR 没识别出合计行。之前取到的是**第一道菜**的单价（¥12，明显错），
    /// 曾经改为"取票面最大金额"也只是个上界；现在按明细行求和得到真正的总额 ¥309。
    func testTenDishReceiptWithoutTotalKeywordUsesItemizedSum() {
        let lines = [
            "湘菜馆", "小炒黄牛肉 68.00", "干锅花菜 32.00", "农家小炒肉 45.00",
            "剁椒鱼头 88.00", "清炒时蔬 22.00", "米饭 3.00", "茶位 5.00",
            "酸辣土豆丝 18.00", "紫菜蛋花汤 16.00", "拍黄瓜 12.00",
        ]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 30_900, "10 道菜之和 = 309.00，而不是第一道菜 68 或最大项 88")
        XCTAssertEqual(total?.keyword, "明细求和")
    }

    /// 有合计行时不受"最大金额"干扰（合计未必是票面最大值？也要以合计为准）。
    func testKeywordWinsOverLargestAmount() {
        let lines = ["套餐 128.00", "合计 98.00"]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 9_800, "有合计就以合计为准")
        XCTAssertEqual(total?.keyword, "合计")
    }

    /// 明细求和无票面数字佐证时应标为 low 置信度并请用户核对；
    /// 有合计行时则以合计为准（合计带了优惠/税费，行和只是近似）。
    func testItemizedSumIsLowConfidenceWithoutPrintedTotal() {
        let lines = [
            "川味小馆", "宫保鸡丁 38.00", "水煮牛肉 68.00", "干煸四季豆 26.00",
            "麻婆豆腐 22.00", "酸辣汤 18.00", "2026-10-10 19:32",
        ]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 17_200, "38+68+26+22+18 = 172.00")
        XCTAssertEqual(total?.confidence, .low)
        XCTAssertEqual(total?.mismatch, true)

        // 同一张票若认出了合计行，合计优先（可能含优惠，行和会偏高）
        let withTotal = lines + ["合计 168.00"]
        XCTAssertEqual(ReceiptOCR.extractTotal(in: withTotal)?.amountMinor, 16_800)
    }

    /// 重复计数护栏：合计行被 OCR 读花了（没命中任何关键字），于是它被当成一行商品
    /// 又加了一遍，行和变成总额的约 2 倍。此时应回落取最大金额，而不是把总额翻倍。
    func testItemizedSumGuardsAgainstDoubleCountingUnreadTotalLine() {
        // "合计"被 OCR 读花成"合什"——它仍是一行"带文字 + 一个金额"，会被当成商品行再加一遍
        let lines = ["食堂", "红烧肉 30.00", "青菜 10.00", "紫菜蛋花汤 8.00", "合什 48.00"]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 4_800, "行和 96 是重复计数，真值是 48")
        XCTAssertEqual(total?.keyword, "最大金额", "重复计数时应回落取最大金额")
        XCTAssertTrue(total?.mismatch == true)
    }

    /// 另一层保险：纯数字行（无文字）不算商品行，天然不会重复计数。
    func testPureNumberLineIsNotTreatedAsItem() {
        let lines = ["食堂", "红烧肉 30.00", "青菜 10.00", "40.00"]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 4_000, "行和 40 与票面 40 一致")
        XCTAssertEqual(total?.keyword, "明细求和")
        XCTAssertEqual(total?.confidence, .medium, "行和与票面数字一致 → 可给中等置信度")
    }

    /// 优惠/折扣行不能把金额加成反向（parseAmounts 只取正数）。
    func testItemizedSumExcludesDiscountLines() {
        let lines = [
            "便利店",
            "牛奶 12.00",
            "面包 8.00",
            "优惠 -3.00",
        ]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 2_000, "优惠行不应被计入明细和")
    }
}
