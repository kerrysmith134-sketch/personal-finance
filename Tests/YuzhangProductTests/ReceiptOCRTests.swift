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

    /// 合计行定位：优先"含关键词且含数字"的行（避免命中无金额的标题行）。
    func testLikelyTotalLinePreference() {
        let lines = ["星巴克咖啡", "合计", "合计 45.00", "微信支付 45.00"]
        XCTAssertEqual(ReceiptOCR.likelyTotalLine(in: lines), "合计 45.00")
        XCTAssertNil(ReceiptOCR.likelyTotalLine(in: ["星巴克", "拿铁 32.00"]))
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
