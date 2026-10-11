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

    /// 仓库根目录（测试文件在 Tests/<Target>/ 下，往上两级）。
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()   // Tests/YuzhangProductTests
            .deletingLastPathComponent()   // Tests
            .deletingLastPathComponent()   // 仓库根
    }

    /// 缺图就**自己生成**，生成不出来就**明确失败**。
    ///
    /// 此前是 `XCTSkip`：临时目录被清理后，小票识别这条核心链路的集成测试会**静默跳过**，
    /// 测试全绿却什么都没验证（"小票金额只识别到第一个"这类问题就是在这种状态下漏出去的）。
    /// 静默跳过比失败更危险——失败会有人管，跳过不会。
    private func ensureFixture() throws -> URL {
        if FileManager.default.fileExists(atPath: fixtureURL.path) { return fixtureURL }
        let script = repositoryRoot.appendingPathComponent("scripts/make-receipt-fixture.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            throw XCTSkip("生成脚本不存在：\(script.path)")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path, fixtureURL.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              FileManager.default.fileExists(atPath: fixtureURL.path) else {
            XCTFail("小票测试图生成失败（退出码 \(process.terminationStatus)）——"
                    + "这条链路是核心能力，不能悄悄跳过；请确认 python3 与 Pillow 可用")
            throw XCTSkip("已报告失败")
        }
        return fixtureURL
    }

    override func setUpWithError() throws {
        try ensureFixtures()
    }

    /// 所有测试图（主票 / 10 道菜 / 无合计关键字 / 餐厅长票）缺一就现生成。
    /// **不许静默跳过**：小票识别是核心能力，跳过意味着"全绿但没验证"。
    static let fixtureNames = [
        "yz_receipt_fixture.png",
        "yz_receipt_ten_dish.png",
        "yz_receipt_no_total.png",
        "yz_receipt_restaurant.png",
    ]

    func ensureFixtures() throws {
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
        let missing = Self.fixtureNames.filter {
            !FileManager.default.fileExists(atPath: tmp.appending(path: $0).path)
        }
        guard !missing.isEmpty else { return }
        let script = repositoryRoot.appendingPathComponent("scripts/make-receipt-fixture.py")
        guard FileManager.default.fileExists(atPath: script.path) else {
            XCTFail("缺少小票测试图（\(missing.joined(separator: "、"))）且生成脚本不存在")
            return
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["python3", script.path]
        try process.run()
        process.waitUntilExit()
        let stillMissing = Self.fixtureNames.filter {
            !FileManager.default.fileExists(atPath: tmp.appending(path: $0).path)
        }
        if process.terminationStatus != 0 || !stillMissing.isEmpty {
            XCTFail("小票测试图生成失败（退出码 \(process.terminationStatus)，仍缺 \(stillMissing)）——"
                    + "这条链路是核心能力，不能悄悄跳过；请确认 python3 与 Pillow 可用")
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
        try ensureFixtures()
        let data = try Data(contentsOf: tenDishURL)
        let ocr = try await ReceiptOCR.recognize(imageData: data)
        let total = try XCTUnwrap(ReceiptOCR.extractTotal(in: ocr.lines),
                                 "应抽出金额；识别原文：\n\(ocr.text)")
        XCTAssertEqual(total.amountMinor, 26_000, "10 道菜合计 260.00，实际：\(total.line)")
    }

    /// 整张票没有合计关键字时，也不能退化成"第一道菜"。
    func testTenDishReceiptWithoutAnyTotalKeywordEndToEndGetsTotal() async throws {
        try ensureFixtures()
        // 下面仍要求文件存在（缺了就是生成没成功，由 ensureFixtures 报失败）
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

// MARK: 真实小票回归（用户实拍：餐厅多列表格长票，曾经把会员价 -15.3 当成总额）

extension ReceiptOCRTests {
    /// 这张票的真实 OCR 逐行结果（手机号与单号已脱敏，长度保持不变以维持同样的数字串判定）。
    ///
    /// 版式特征与失败原因：
    ///  - 多列表格（菜品名 / 单价 / 数量 / 小计分处不同高度），几何行重建必然错位；
    ///  - 「应付金额」标签与隔壁列的会员价「-15.3」恰好同高 → 被并成一行；
    ///  - 真正的总额 217.9 字号最大，却和下一行的「操作员：…」并排。
    /// 因此抽取必须同时依赖三个信号：关键字、**邻行**取值、以及**金额字高**强调。
    static let columnarReceiptLines = [
            "味人",
            "一会员价  免辣）  女き費魚（不能  特船  1/份  数尾  小汁  18",
            "-会员价  純烤。鲜切盐筋  （10串）  -会员价  纯烤•招牌肉筋  22  3.5  10/串  1/份  $1.1  22  35",
            "純烤•鮮切牛肉",
            "-会员价  （纯瘦）  3.9  10/串  -2.1  39",
            "魷鱼（甜辣）",
            "-会员价  7  2/4",
            "14",
            "冰排  2.8  0.2",
            "-冷员价  18",
            "豆及黃m肪  1/份",
            "•冷员价  23",
            "-会员价  純烤。招牌海饼  8  1/份",
            "“会员价  蒜包鸿肉串  3.5  1/份",
            "娃哈哈AD何  6/串  -1.",
            "-做法；冰  6  21",
            "枝味）  汉斯小木屋（荔  6  1/瓶  *1.8  6",
            "-做法：冰  1/ilA  6",
            "青岛白哩",
            "-做法：冰  12  1/瓶",
            "-菜品原价  12",
            "整单备注：烧烤一半辣一半免辣  233.2",
            "-会员价",
            "应付金额  -15.3",
            "操作员：13800138000  217.9",
            "单号：112609221908030539999999  打印时间：2026/09/22 19:46:47"
    ]
    static let columnarReceiptHeights: [Double] = [0.0105, 0.0263, 0.0288, 0.0262, 0.0225, 0.0237, 0.0165, 0.0132, 0.0146, 0.0147, 0.0176, 0.0148, 0.0252, 0.0248, 0.0275, 0.0267, 0.0313, 0.0280, 0.0262, 0.0289, 0.0320, 0.0534, 0.0312, 0.0616, 0.0429, 0.0540]
    static let columnarReceiptAmountHeights: [Double] = [0.0000, 0.0191, 0.0204, 0.0000, 0.0193, 0.0000, 0.0165, 0.0132, 0.0146, 0.0135, 0.0176, 0.0147, 0.0203, 0.0238, 0.0204, 0.0177, 0.0231, 0.0193, 0.0000, 0.0244, 0.0174, 0.0295, 0.0000, 0.0235, 0.0429, 0.0540]

    func testColumnarReceiptGetsPaidAmount() {
        let total = ReceiptOCR.extractTotal(
            in: Self.columnarReceiptLines,
            heights: Self.columnarReceiptHeights,
            amountHeights: Self.columnarReceiptAmountHeights
        )
        XCTAssertEqual(total?.amountMinor, 21_790, "应付金额是 217.9，不是第一个菜价 18、也不是会员价 15.3、更不是原价 233.2")
        XCTAssertEqual(total?.keyword, "应付")
        XCTAssertEqual(total?.confidence, .high, "关键字与「最大字号金额」互相印证 → 高置信")
        XCTAssertEqual(total?.mismatch, false)
    }

    /// 没有字高信息时（例如只有文本、没有版面），「应付金额」这行到底指哪个数字是
    /// **无从判断**的——此时必须老实退回兜底并标记"请核对"，而不是猜一个数。
    /// 关键是不能取到优惠额 15.30（那正是最初的真实 bug）。
    func testColumnarReceiptWithoutHeightsDoesNotTrustKeywordAlone() {
        let total = ReceiptOCR.extractTotal(in: Self.columnarReceiptLines)
        XCTAssertNotNil(total)
        XCTAssertNotEqual(total?.amountMinor, 1_530, "绝不能把会员价 -15.3 当成消费额")
        XCTAssertNotEqual(total?.confidence, .high, "无字高佐证时不应给出高置信")
    }

    /// 关键字行本身没有金额、邻近也没有纯金额行时，**不能**去抓附近任意一行的数字。
    /// 这是设备上真实的失败：总额被取成 ¥7（会员价那一行），而票面最大金额是 ¥233.20。
    func testKeywordDoesNotGrabArbitraryNearbyAmount() {
        let lines = [
            "红烧黄鱼 18.00",           // 1
            "会员价 7.00",              // 2  ← 曾经被当成总额
            "纯烤牛肉 39.00",           // 3
            "会员价 -15.30",            // 4
            "菜品原价 233.20",          // 5
            "应付金额",                 // 6  ← 关键字行，本身没有金额
            "操作员：13800138000 217.9", // 7  ← 真总额（大字号）
        ]
        // 有字高：强调金额是 217.9 → 关键字行取它
        let heights = [0.02, 0.02, 0.02, 0.02, 0.03, 0.03, 0.06]
        let total = ReceiptOCR.extractTotal(in: lines, heights: heights, amountHeights: heights)
        XCTAssertEqual(total?.amountMinor, 21_790, "应取最大字号金额，而不是邻近的 7.00")

        // 没有字高：也不能抓 7.00（量级护栏会否掉明显偏小的数）
        let noHeights = ReceiptOCR.extractTotal(in: lines)
        XCTAssertNotEqual(noHeights?.amountMinor, 700, "绝不能取会员价那一行的 7.00")
    }

    /// 负号是优惠/折扣，不是消费额。
    func testNegativeAmountsAreNotParseableAsAmounts() {
        XCTAssertEqual(ReceiptOCR.parseAmounts("-15.3"), [])
        XCTAssertEqual(ReceiptOCR.parseAmounts("优惠 -5.00"), [])
    }

    /// 日期时间整段剔除：否则 2026/09/22 会变成 2026.00 / 9.00 / 22.00 三个假金额。
    func testDateTimeFragmentsAreNotAmounts() {
        XCTAssertEqual(ReceiptOCR.parseAmounts("2026/09/22 19:46:47"), [])
        XCTAssertEqual(ReceiptOCR.parseAmounts("2026-10-10 09:12"), [])
        XCTAssertEqual(ReceiptOCR.parseAmounts("打印时间：2026/09/22 19:46:47"), [])
    }

    /// 关键字行本身没有正数时，往后看一到两行取值（总额单独排版是常态）。
    func testKeywordLineFallsThroughToNextLine() {
        let total = ReceiptOCR.extractTotal(in: ["应付金额", "操作员：13800138000  217.9"])
        XCTAssertEqual(total?.amountMinor, 21_790)
    }

    /// 字高强调独立生效：整张票没有任何合计关键字时，取字号最大的金额。
    func testEmphasizedAmountWinsWithoutKeyword() {
        let lines = ["宫保鸡丁 38.00", "水煮牛肉 68.00", "紫菜蛋花汤 18.00", "217.90"]
        let heights = [0.02, 0.02, 0.02, 0.06]
        let amountHeights = [0.02, 0.02, 0.02, 0.06]
        let em = ReceiptOCR.emphasizedAmount(in: lines, heights: amountHeights)
        XCTAssertEqual(em?.amount, 21_790)
        let total = ReceiptOCR.extractTotal(in: lines, heights: heights, amountHeights: amountHeights)
        XCTAssertEqual(total?.amountMinor, 21_790)
        XCTAssertEqual(total?.keyword, "最大字号金额")
    }
}

// MARK: 餐厅长票版式（端到端：标签行 + 折扣 + 邻行大字号总额）

extension ReceiptOCRTests {
    private var restaurantURL: URL {
        URL(fileURLWithPath: NSTemporaryDirectory()).appending(path: "yz_receipt_restaurant.png")
    }

    /// 复现真实失败版式：总额标签与折扣金额分行、总额单独一行且字号最大。
    /// 期望 217.90 —— 不是第一道菜的 88、不是会员价的 15.30、也不是原价的 233.20。
    func testRestaurantReceiptEndToEndGetsPaidAmount() async throws {
        try ensureFixtures()
        try XCTSkipUnless(FileManager.default.fileExists(atPath: restaurantURL.path),
                          "缺少餐厅小票测试图（跑 scripts/make-receipt-fixture.py 生成）")
        let data = try Data(contentsOf: restaurantURL)
        let ocr = try await ReceiptOCR.recognize(imageData: data)
        let total = try XCTUnwrap(
            ReceiptOCR.extractTotal(in: ocr.lines, heights: ocr.lineHeights, amountHeights: ocr.lineAmountHeights),
            "应抽出金额；识别原文：\n\(ocr.text)"
        )
        XCTAssertEqual(total.amountMinor, 21_790, "实付 217.90，实际依据行：\(total.line)")
        XCTAssertNotEqual(total.amountMinor, 8_800)
        XCTAssertNotEqual(total.amountMinor, 1_530)
        XCTAssertNotEqual(total.amountMinor, 23_320)
    }
}

// MARK: 设备实测行（用户 iPhone 截图里的「票面金额候选」反推）

extension ReceiptOCRTests {
    /// 这一组行来自用户 iPhone 上实际的识别结果（从他的截图逐条摘下来的），
    /// 与模拟器识别出的行不完全相同——设备 Vision 与模拟器并不一致，
    /// 所以"模拟器通过"不等于"设备通过"，必须用设备的数据来锁。
    ///
    /// 设备上的真实失败：总额取成了 ¥7（会员价那一行），票面最大金额是 ¥233.20。
    static let deviceReceiptLines = [
        "味人",
        "-会员价  電辣)  红烧薄魚（不能  18  1/份  数藏  小计  18",
        "純烤。鲜切出筋  （10串）  22  1/份",
        "-会员价  纯烤。招牌肉筋  3.5  10/串",
        "純烤。鲜切牛肉",
        "-会员价  （纯瘦）  3.9  10/串  22.1  39",
        "魷鱼（甜辣）",
        "-会员价  7  2/串",
        "·会员价  HI•4装E腐  2.8  4/1  0.2  14",
        "-冷员价  23",
        "豆皮撕面筋  1/份",
        "禁员价  纯烤。招牌湾餅  8  1/份",
        "-会员价  蒜包鸿肉串  3.5  1/份",
        "娃哈哈AD钙  6/串  -1.",
        "-做法; 冰  6  21",
        "枝味）  汉斯小木屋（藏  6  1/瓶  11.8  6",
        "-做法: 冰  12  1/補",
        "青岛白啤",
        "-菜品原价  12",
        "糖单备注: 烧烤...半辣一半兔辣  233.2",
        "-会员价  -15.3",
        "应付金额",
        "操作员: 13800138000  217.9",
        "单号: 112609221908030539999999  打印时间: 2026/09/22 19:46:47",
    ]

    /// 有字高（App 实际会传）：总额必须是最大字号的 217.9。
    func testDeviceReceiptPicksEmphasizedTotal() {
        // 金额字高：只有「操作员…217.9」那行的金额被放大（真实票面正是如此）
        var amountHeights = Array(repeating: 0.02, count: Self.deviceReceiptLines.count)
        amountHeights[22] = 0.06           // "操作员: … 217.9"
        amountHeights[19] = 0.03           // "…233.2"
        amountHeights[1] = 0.021
        let total = ReceiptOCR.extractTotal(
            in: Self.deviceReceiptLines, heights: amountHeights, amountHeights: amountHeights
        )
        XCTAssertEqual(total?.amountMinor, 21_790, "应取最大字号金额 217.9，实际依据行：\(total?.line ?? "nil")")
        XCTAssertNotEqual(total?.amountMinor, 700, "绝不能取会员价那一行的 7.00")
        XCTAssertNotEqual(total?.amountMinor, 1_800, "也不能取含「小计」字样的那一行的 18")
    }

    /// 没有字高时也不能给出一个明显不合理的小数字（量级护栏）。
    func testDeviceReceiptWithoutHeightsNeverReturnsTinyAmount() {
        let total = ReceiptOCR.extractTotal(in: Self.deviceReceiptLines)
        XCTAssertNotEqual(total?.amountMinor, 700)
        XCTAssertNotEqual(total?.amountMinor, 1_800)
        XCTAssertNotEqual(total?.amountMinor, 100)
        // 拿不到高置信就明确标记请核对，而不是装作确定
        XCTAssertNotEqual(total?.confidence, .high)
    }
}

// MARK: 商户名只从票头取 + 读不出就回退（用户反馈：菜名被当成商户名）

extension ReceiptOCRTests {
    /// 用户反馈的真实问题：商户名变成了「红烧薄魚」——那是一道菜，不是店名。
    /// 关键断言：票面中部的明细行**永远不能**成为商户名。
    func testDishLineIsNeverUsedAsMerchant() {
        let merchant = ReceiptOCR.merchantCandidate(in: Self.deviceReceiptLines)
        XCTAssertNil(merchant, "这张票的票头读不出店名（首行是「味人」这种碎片），应返回 nil 让调用方回退")
        for line in Self.deviceReceiptLines {
            XCTAssertNotEqual(merchant, line)
        }
        XCTAssertNotEqual(merchant, "红烧薄魚")
        XCTAssertNotEqual(merchant, "豆皮撕面筋")
    }

    /// 票头有真正的店名时要取到，且优先取字最大的那行（店名通常最大）。
    func testMerchantComesFromHeaderAndPrefersLargestText() {
        let lines = ["欢迎光临", "川味小馆（建国路店）", "单号：112609221908030539999999",
                     "宫保鸡丁  38.00", "合计  88.00"]
        let heights = [0.02, 0.05, 0.02, 0.02, 0.03]
        XCTAssertEqual(ReceiptOCR.merchantCandidate(in: lines, heights: heights), "川味小馆（建国路店）")
        // 没有字高信息时退回第一行可用候选
        XCTAssertEqual(ReceiptOCR.merchantCandidate(in: lines), "川味小馆（建国路店）")
    }

    /// 票头若只有计数/单号/时间等信息，不能硬凑出一个商户名。
    func testHeaderNoiseIsNotMistakenForMerchant() {
        let lines = ["4人", "桌号 A12", "2026/09/22 19:46:47", "单号：112609221908030539999999", "宫保鸡丁 38.00"]
        XCTAssertNil(ReceiptOCR.merchantCandidate(in: lines))
    }

    /// 票面类型决定兜底名——读不出店名时回退成「餐厅」，绝不用菜名充数。
    func testReceiptKindDrivesFallbackName() {
        XCTAssertEqual(ReceiptOCR.receiptKind(in: Self.deviceReceiptLines), .dining)
        XCTAssertEqual(ReceiptOCR.receiptKind(in: Self.deviceReceiptLines).fallbackMerchantName, "餐厅")

        let supermarket = ["永辉超市", "收银台 03", "生鲜 12.80", "合计 12.80"]
        XCTAssertEqual(ReceiptOCR.receiptKind(in: supermarket), .retail)
        XCTAssertEqual(ReceiptOCR.receiptKind(in: supermarket).fallbackMerchantName, "商店")

        XCTAssertEqual(ReceiptOCR.receiptKind(in: ["POS 001", "TOTAL 20.00"]).fallbackMerchantName, "商户")
    }
}

// MARK: 设备实测行（第二张：芙蓉堂·中国菜，用户 iPhone 识别成 ¥1）

extension ReceiptOCRTests {
    /// 这张票的真实失败：打印版式把**金额列整体上移了一个行距**
    /// （标签 midY 与金额 midY 稳定相差 ≈0.0195，而行距就是 0.0205）。
    /// 于是「最近的金额」永远配到上一行：实收取到「收款」的 0.00，
    /// 最后走到兜底又抓到地址里的「660号」→ ¥660；App 上表现为 ¥1。
    ///
    /// 正确做法不是"找最近的金额"，而是把标签列与金额列各当作一条序列，
    /// 用**算术自洽**（应收 − 优惠 ≈ 实收）来挑选偏移量。
    static let furongReceiptLines = [
            "预結单",
            "YY000102-260514-0003  客位：301-陆",
            "二楼包间",
            "服务员：  2026/5/14 墨期四 上午 11:19:3€",
            "开始时间：",
            "結束时间：  008-安相相 打印次数：第1次打印",
            "打印人：",
            "品项發：  697.00  最低消费补齐：0.00",
            "服务费：  0.00",
            "品项  数選 单位 单价 小汁",
            "凉菜  例  58.00  58.00",
            "捞汁河虾仁空心1.00  例  88.00  88.00",
            "五香川牛肉  1.00  88.00  赠",
            "1.00 例  88.00",
            "大果盘",
            "热菜  例48.00  48.00",
            "白灼西兰薈  1.00  128.00",
            "萬盤煎酸羊肚菌1.00  例 128.00  138.00",
            "1.00  例138.00",
            "蒜蓉糊鑫您球",
            "面点  5.00  10.00",
            "米饭  2.00位",
            "酒水  1.00  壶139.00 139.00",
            "汉中仙囊",
            "优惠會應  88.00",
            "赠送优惠",
            "697.00",
            "应收：  88.00",
            "优惠；  609.00",
            "实收：  0.00",
            "收款：  -609.00",
            "找零：  ＊*******＊**＊**＊火*＊＊＊＊＊*た*＊六＊＊＊",
            "收款员：安相相",
            "电话：  陕西省西安市长安区国家民用航天产！",
            "地址：  基地东长安街660号陕建航天新天地i",
            "天财商龙 Wh为FCSL.COM.CN"
    ]

    func testOffsetAmountColumnIsRealignedByArithmetic() {
        // 纯文本即可（顺序配对不依赖字高）
        let total = ReceiptOCR.extractTotal(in: Self.furongReceiptLines)
        XCTAssertEqual(total?.amountMinor, 60_900, "实收应为 609.00，实际依据行：\(total?.line ?? "nil")")
        XCTAssertEqual(total?.keyword, "实收")
        XCTAssertNotEqual(total?.amountMinor, 100, "不能取「第1次打印」里的 1")
        XCTAssertNotEqual(total?.amountMinor, 66_000, "不能取地址里的「660号」")
        XCTAssertNotEqual(total?.amountMinor, 0)
    }

    /// 这张票的票头读不出店名（首行是「预结单」，其余是包间/服务员/时间），
    /// 必须返回 nil 让调用方回退为「餐厅」——不能把「二楼包间」当成商户。
    func testFurongHeaderYieldsNoMerchantSoCallerFallsBack() {
        XCTAssertNil(ReceiptOCR.merchantCandidate(in: Self.furongReceiptLines))
        XCTAssertEqual(ReceiptOCR.receiptKind(in: Self.furongReceiptLines).fallbackMerchantName, "餐厅")
    }

    /// 地址里的门牌号不是金额。
    func testAddressHouseNumberIsNotAnAmount() {
        XCTAssertEqual(ReceiptOCR.parseAmounts("基地东长安街660号陕建航天新天地"), [])
        XCTAssertEqual(ReceiptOCR.parseAmounts("东长安街 660 号"), [])
    }

    /// 紧贴字母的整数是编号/次数，不是金额；带小数点的金额不受影响。
    func testLetterAdjacentIntegersAreNotAmounts() {
        XCTAssertEqual(ReceiptOCR.parseAmounts("第1次打印"), [], "「第1次」的 1 不是金额")
        XCTAssertEqual(ReceiptOCR.parseAmounts("-llllll1111"), [], "分隔线被读成字母时的 1111 不是金额")
        XCTAssertEqual(ReceiptOCR.parseAmounts("例138.00"), [13_800], "带小数的金额即使是紧贴单位也要认")
    }
}

// MARK: - 失败文案（用户看到的必须是"能照着做"的一句话）

extension ReceiptOCRTests {
    /// 底层错误翻成人话：不能说枚举名，要能照着做。
    func testErrorCopyIsActionable() {
        XCTAssertTrue(RecordErrorCopy.message(for: RecordPipelineError.missingAmount).contains("金额"))
        XCTAssertTrue(RecordErrorCopy.message(for: RecordPipelineError.missingAccount).contains("账户"))

        let transfer = RecordErrorCopy.message(forDescription: "transferRequiresDestination")
        XCTAssertTrue(transfer.contains("转给谁"), "要告诉用户怎么说：\(transfer)")
        XCTAssertTrue(transfer.contains("转给妈妈"), "最好给个例句")

        let same = RecordErrorCopy.message(forDescription: "transferSourceEqualsDestination")
        XCTAssertTrue(same.contains("同一个账户"))

        let fx = RecordErrorCopy.message(for: RecordPipelineError.fxRateUnavailable(from: .usd, to: .cny))
        XCTAssertTrue(fx.contains("汇率"))
        XCTAssertTrue(fx.contains("连上网"), "离线是这个错的最常见原因，要说清怎么办")

        // 未知错误也要有可读文案，不能只丢枚举名
        let unknown = RecordErrorCopy.message(forDescription: "someWeirdInternalError")
        XCTAssertFalse(unknown.isEmpty)
        XCTAssertTrue(unknown.contains("没能记上") || unknown.contains("someWeirdInternalError"))
    }
}

// MARK: - 云端 AI 开关的真实状态（不能静默降级）

extension ReceiptOCRTests {
    /// 开关开着但没配好时必须明说"实际仍走本地"——否则用户以为在用 AI，其实没有。
    func testCloudStatusTellsTheTruth() {
        XCTAssertEqual(CloudAIStatus.resolve(enabled: false, hasKey: true, baseURL: "https://x", model: "m"), .off)

        let unconfigured = CloudAIStatus.resolve(enabled: true, hasKey: false, baseURL: "https://x", model: "m")
        XCTAssertEqual(unconfigured, .enabledButUnconfigured)
        XCTAssertTrue(unconfigured.isDegraded)
        XCTAssertTrue(unconfigured.headline.contains("只走本地"), unconfigured.headline)

        // 地址或模型为空同样算没配好
        XCTAssertTrue(CloudAIStatus.resolve(enabled: true, hasKey: true, baseURL: "  ", model: "m").isDegraded)
        XCTAssertTrue(CloudAIStatus.resolve(enabled: true, hasKey: true, baseURL: "https://x", model: "").isDegraded)

        let configured = CloudAIStatus.resolve(enabled: true, hasKey: true, baseURL: "https://x", model: "mimo")
        XCTAssertEqual(configured, .configured(model: "mimo"))
        XCTAssertFalse(configured.isDegraded)
        XCTAssertTrue(configured.headline.contains("mimo"))
        XCTAssertTrue(configured.headline.contains("退回本地"), "要说明失败时的降级行为")
    }
}

// MARK: - 密钥存储搬迁（密钥不该躺在 UserDefaults 明文里）

extension ReceiptOCRTests {
    /// 搬迁：读到旧明文 → 写进安全存储 → **抹掉旧位置**（否则搬了等于没搬）。
    func testMigratesLegacyKeyIntoSecureStoreAndRemovesPlaintext() throws {
        let suiteName = "yz-secret-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("sk-legacy-secret", forKey: SecretMigration.defaultsKey)
        let secure = InMemorySecretStore()

        let migrated = SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: secure, defaults: defaults
        )
        XCTAssertTrue(migrated)
        XCTAssertEqual(secure.read(SecretMigration.defaultsKey), "sk-legacy-secret", "密钥应进入安全存储")
        XCTAssertNil(defaults.string(forKey: SecretMigration.defaultsKey), "明文位置必须被抹掉")
    }

    /// 幂等：没有旧值时不做事；重复调用不会把已有密钥弄丢。
    func testMigrationIsIdempotentAndNonDestructive() throws {
        let suiteName = "yz-secret-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let secure = InMemorySecretStore()

        XCTAssertFalse(SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: secure, defaults: defaults
        ), "没有旧值时不该报告搬迁")

        secure.save("sk-already-there", for: SecretMigration.defaultsKey)
        XCTAssertFalse(SecretMigration.migrateToSecureStore(
            key: SecretMigration.defaultsKey, secureStore: secure, defaults: defaults
        ))
        XCTAssertEqual(secure.read(SecretMigration.defaultsKey), "sk-already-there", "已有密钥不能被覆盖或清掉")
    }

    /// 第 11 轮 TDD：**记账失败的话必须"能据此行动"**，不能把枚举名甩给用户。
    ///
    /// 发现：`RecordErrorCopy` 只在批量确认路径用了，而**单笔确认**（最高频）直接
    /// `String(describing: error)` → 用户看到的是 `accountNotFound(9F3B…)`。
    func testRecordErrorCopyCoversEveryFailureTheUserCanHit() {
        let cases: [(RecordPipelineError, String)] = [
            (.missingAmount, "金额"),
            (.missingAccount, "账户"),
            (.accountHintNotFound("招行"), "招行"),
            (.missingMerchantResolution, "商户"),
            (.fxRateUnavailable(from: .cny, to: .usd), "汇率"),
        ]
        for (error, keyword) in cases {
            let message = RecordErrorCopy.message(for: error)
            XCTAssertTrue(message.contains(keyword), "\(error) 的文案要提到「\(keyword)」：\(message)")
            XCTAssertFalse(message.contains("RecordPipelineError"), "不能出现枚举名：\(message)")
        }
    }

    /// 上游拍成字符串时（批量路径）也要翻得出人话，且提到账户/金额这类可行动信息。
    func testRecordErrorCopyTranslatesDescriptions() {
        let cases = [
            "accountNotFound(9F3B)",
            "transferRequiresDestination",
            "transferSourceEqualsDestination",
            "invalidAmount",
            "idempotencyConflict(existingTransactionID: ...)",
        ]
        for text in cases {
            let message = RecordErrorCopy.message(forDescription: text)
            XCTAssertFalse(message.isEmpty)
            XCTAssertFalse(message.contains(text), "不该原样回显底层错误：\(message)")
            XCTAssertFalse(message.contains("("), "不该把参数括号带出来：\(message)")
        }
    }
}
