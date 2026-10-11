import XCTest
import Foundation
@testable import YuzhangProduct

// MARK: 用户真机案例：芙蓉堂·中国菜 预结单（六列表格 + 五段汇总）

/// 用户第二次发来的真实小票（原图可复现），版式有三个新特点：
///   ① 六列（品项/数量/单位/单价/小计/注），菜名与单价被 OCR 打碎成多行；
///   ② 分区表头（凉菜/热菜/面点/酒水）本身没有金额；
///   ③ 底部五段汇总：应收 697.00 / 优惠 88.00 / 实收 609.00 / 收款 0.00 / 找零 -609.00。
///
/// **Vision 把汇总区的标签一个都没读出来**，只剩 5 个裸数字，
/// 于是关键词层全线失效，落入"明细求和"——把客位号 301、时间残片 3、总额行 697 当成菜价，
/// 求和得 ¥1006（比票面最大金额还大）。下面第一组的 32 行就是那次识别的**逐字原文**。
///
/// 正确答案是**实收 ¥609.00**（真正付掉的钱），不是应收/品项费 697.00（折扣前）、
/// 不是优惠 88.00、不是收款 0.00、更不是找零 -609.00。
final class ReceiptSummaryBlockTests: XCTestCase {

    /// 真实照片经 Vision 识别后的 32 行原文（一字未改，含 OCR 的错字：
    /// 「品项發」应为「品项费」、「墨期四」应为「星期四」、「优惠僧應」应为「优惠信息」）。
    private let furongtangLines = [
        "芙蓉堂•中国菜",
        "预结单",
        "NO: YY000102-260514-0003",
        "厅：  二楼包间  客位：301-陆",
        "人数：3  席数：1",
        "服务员：  2026/5/14墨期四 上午11:19:3€",
        "开始时间：",
        "结束时间：  008-安相相 打印次数：第1次打印",
        "打印人：",
        "品项發：  697.00  最低消费补齐：0.00",
        "服务爽：  0.00  小计  注",
        "品顶  数隆 单位 单价",
        "凉菜  58.00  58.00",
        "捞汁河虾仁空心1.00  例  88.00",
        "1.00  88.00  赠",
        "五香秦川牛肉  例  88.00  88.00",
        "大果盘  1.00",
        "热菜  例48.00  48.00",
        "1.00  128.00",
        "芦鲜煎酸羊肚菌1.00  例128.00",
        "例 138.00  138.00",
        "蒜荠糊絃虾球  1.00",
        "面点  位  5.00  10.00",
        "米饭  2.00",
        "酒水  壶 139.00  139.00",
        "汉中仙馨  1.00",
        "优惠僧應  88.00",
        "697.00",
        "88.00",
        "609.00",
        "0.00",
        "-609.00",
    ]

    /// 核心断言：抽出实收 609.00，且明确不是那四个相邻的坑。
    func testExtractsPaidAmountNotGrossNorChange() {
        let total = ReceiptOCR.extractTotal(in: furongtangLines)
        XCTAssertNotNil(total, "必须抽出金额，而不是放弃")
        XCTAssertEqual(total?.amountMinor, 60_900, "实收 609.00 —— 实际付掉的钱")
        XCTAssertNotEqual(total?.amountMinor, 69_700, "应收/品项费 697.00 是折扣前的数，不是消费额")
        XCTAssertNotEqual(total?.amountMinor, 8_800, "优惠 88.00 不是消费额")
        XCTAssertNotEqual(total?.amountMinor, 0, "收款 0.00 是刷卡支付的「现金收款」")
        XCTAssertNotEqual(total?.amountMinor, -60_900, "找零 -609.00 不是消费额")
        XCTAssertEqual(total?.keyword, "汇总区（应收−优惠）")
    }

    /// 折扣票必须如实标注"与合计不一致"，让用户在确认卡上看到原价与实付的差。
    func testDiscountReceiptIsFlaggedForReview() {
        let total = ReceiptOCR.extractTotal(in: furongtangLines)
        XCTAssertTrue(total?.mismatch == true, "697 与 609 不一致（有 88 优惠），必须请用户核对")
        XCTAssertEqual(total?.confidence, .medium)
        XCTAssertTrue(total?.line.contains("609.00") == true, "依据行要能看到实收那一行：\(total?.line ?? "nil")")
    }

    /// 旧实现在这张票上给出 ¥1006（明细求和把非商品行加了进去）。
    /// 这条用例把那个具体错值钉死，防止回归。
    func testNeverReturnsTheFragmentedItemizedSum() {
        let total = ReceiptOCR.extractTotal(in: furongtangLines)
        XCTAssertNotEqual(total?.amountMinor, 100_600, "¥1006 是「客位 301 + 时间残片 3 + 总额行 697 + 零碎 5」凑出来的假数")
    }

    /// 抽出金额不能比票面最大金额还大——总额一定是票面的上界。
    func testExtractedTotalIsWithinTicketRange() {
        let total = ReceiptOCR.extractTotal(in: furongtangLines)
        let largest = ReceiptOCR.maxPlausibleAmount(in: furongtangLines)?.amount ?? 0
        XCTAssertLessThanOrEqual(total?.amountMinor ?? .max, largest, "抽出的金额不该超过票面最大金额")
    }

    /// 即便标签被读出来了（干净的渲染件），也必须取实收而不是应收。
    func testLabeledSummaryAlsoPicksReceivedAmount() {
        let lines = [
            "芙蓉堂·中国菜", "预结单",
            "品项费：  697.00",
            "优惠信息",
            "应收：  697.00",
            "优惠：  88.00",
            "实收：  609.00",
            "收款：  0.00",
            "找零：  -609.00",
        ]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 60_900, "标签齐全时「实收」优先于「应收/收款」")
        XCTAssertNotEqual(total?.amountMinor, 0, "「收款 0.00」不能胜出")
    }
}

// MARK: 明细求和的加固（三条判定各自可失败）

extension ReceiptSummaryBlockTests {
    /// 客位号/房号这类**不带小数点的整数**不是金额。
    func testGuestSeatNumberIsNotAnAmount() {
        let total = ReceiptOCR.extractTotal(in: ["厅：  二楼包间  客位：301-陆", "拿铁 32.00", "蛋糕 18.00"])
        XCTAssertEqual(total?.amountMinor, 5_000, "只该加 32+18；客位 301 不是 ¥301.00")
    }

    /// 汇总行（一行两个数）不是商品行：旧实现把「品项费 697.00 最低消费补齐 0.00」加了一遍。
    /// 这里刻意用 OCR 读花的「品项發」（真实结果），让关键词层命不中，才能验到明细求和的判定。
    func testSummaryLineWithTwoNumbersIsNotAnItem() {
        let total = ReceiptOCR.extractTotal(in: ["品项發：  697.00  最低消费补齐：0.00", "拿铁 32.00", "蛋糕 18.00"])
        XCTAssertEqual(total?.amountMinor, 5_000, "汇总行不能被当成一道菜再加一遍")
        // 标签正常时则以标签为准（这是关键词层的职责，不是明细求和）
        XCTAssertEqual(ReceiptOCR.extractTotal(in: ["品项费：  697.00  最低消费补齐：0.00"])?.amountMinor, 69_700,
                       "「品项费」是可识别的汇总标签，应直接取值")
    }

    /// 时间残片（无小数点）不是金额。
    func testTimeFragmentIsNotAnAmount() {
        let total = ReceiptOCR.extractTotal(in: ["服务员：  2026/5/14星期四 上午11:19", "拿铁 32.00", "蛋糕 18.00"])
        XCTAssertEqual(total?.amountMinor, 5_000, "日期时间不能产出金额")
    }

    /// 汇总区块算术：只有自洽时才认，不自洽时必须放弃（不能凭空算一个数出来）。
    func testSummaryBlockRequiresArithmeticAgreement() {
        // 自洽：697 − 88 = 609 在列里
        let good = ReceiptOCR.summaryBlockNet(in: ["697.00", "88.00", "609.00", "0.00", "-609.00"])
        XCTAssertEqual(good?.amount, 60_900)
        XCTAssertEqual(good?.gross, 69_700)
        XCTAssertEqual(good?.discount, 8_800)

        // 不自洽：697 − 88 = 609 但列里没有 609
        XCTAssertNil(ReceiptOCR.summaryBlockNet(in: ["697.00", "88.00", "600.00", "0.00"]),
                     "差值不在列里就不能认")
        // 竖排的几道菜单价（只有两个数）不构成汇总区
        XCTAssertNil(ReceiptOCR.summaryBlockNet(in: ["58.00", "88.00"]), "少于 3 个数不成区块")
        // 折扣比应收还大，语义不成立
        XCTAssertNil(ReceiptOCR.summaryBlockNet(in: ["50.00", "88.00", "62.00", "0.00"]),
                     "优惠大于应收 → 不是汇总区")
    }

    /// 不带折扣的正常票（应收 = 实收）在标签丢失时也不能编造差值。
    func testSummaryBlockIgnoresNonDiscountBlock() {
        // 应收取不到标签、又没有自洽差值 → 不该命中区块层，交给常规层级
        let lines = ["川味小馆", "宫保鸡丁 38.00", "水煮牛肉 68.00", "合计 106.00"]
        XCTAssertNil(ReceiptOCR.summaryBlockNet(in: lines))
        XCTAssertEqual(ReceiptOCR.extractTotal(in: lines)?.amountMinor, 10_600, "常规合计层照常工作")
    }

    /// 页脚文字行不能破坏尾部数字段的识别（票尾常有收款员/地址）。
    func testSummaryBlockSurvivesTextFooter() {
        let lines = ["697.00", "88.00", "609.00", "0.00", "-609.00",
                     "收款员： 安相相", "电话：", "地址： 陕西省西安市长安区"]
        let total = ReceiptOCR.extractTotal(in: lines)
        XCTAssertEqual(total?.amountMinor, 60_900, "页脚文字行之后仍要能认出汇总区块")
    }

    /// 座位号/编号不是金额：不能因为字大就被当成"最大字号金额"而误报"实付与合计不一致"。
    /// （真实照片上「客位：301-陆」的 301 字高最高，把实收 609 误标成了"有矛盾"。）
    func testSeatNumberIsNotAnEmphasizedAmount() {
        let lines = ["厅： 二楼包间 客位：301-陆", "拿铁 32.00", "蛋糕 18.00", "合计 50.00"]
        let heights = [0.040, 0.020, 0.020, 0.020]
        XCTAssertNil(ReceiptOCR.emphasizedAmount(in: lines, heights: heights), "301 不带小数点，不是金额")
    }
}

// MARK: 整图端到端（六列版式夹具）

extension ReceiptSummaryBlockTests {
    private static let fixturesDirectory: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)

    private func fixtureURL(named name: String) throws -> URL {
        let url = Self.fixturesDirectory.appendingPathComponent(name)
        guard FileManager.default.fileExists(atPath: url.path) else {
            XCTFail("缺少小票测试图 \(name)（应在 Tests/YuzhangProductTests/Fixtures 里）——"
                    + "这是核心能力的回归用例，缺图必须失败而不是跳过")
            throw XCTSkip("已报告缺图失败")
        }
        return url
    }

    /// 六列表格 + 分区表头 + 五段汇总，整张图过 Vision：必须是实收 609.00。
    func testFurongtangLayoutImageEndToEnd() async throws {
        let url = try fixtureURL(named: "yz_receipt_furongtang.png")
        let data = try Data(contentsOf: url)
        let ocr = try await ReceiptOCR.recognize(imageData: data)
        let total = try XCTUnwrap(
            ReceiptOCR.extractTotal(in: ocr.lines, heights: ocr.lineHeights, amountHeights: ocr.lineAmountHeights),
            "应抽出金额；识别原文：\n\(ocr.text)"
        )
        XCTAssertEqual(total.amountMinor, 60_900,
                       "实收 609.00；实际依据行：\(total.line)（关键词 \(total.keyword)）")
        XCTAssertNotEqual(total.amountMinor, 69_700, "应收 697.00 是折扣前的数")
        XCTAssertNotEqual(total.amountMinor, 8_800, "优惠 88.00 不是消费额")
        XCTAssertNotEqual(total.amountMinor, 0, "收款 0.00 不是消费额")
    }
}

// MARK: 商户名：编号行不能冒充店名

extension ReceiptSummaryBlockTests {
    /// 真实照片（设备端 Vision 的 37 行）：票头「芙蓉堂·中国菜」整行没被读出来，
    /// 于是窗口里只剩「NO： YY000102-260514-0003」，被当成了店名——
    /// 用户看到的待确认卡标题变成一串订单号。
    /// 正确行为：认不出店名 → 返回 nil，由调用方回退成票面类型名（餐厅）并如实说明。
    func testOrderNumberIsNotAMerchantName() {
        let lines = [
            "预结单",
            "NO：  YY000102-260514-0003",
            "厅： 二楼包间 客位：",
            "人数：3  席数：1",
            "品项姿：  697.00  最低消费补齐：0.00",
        ]
        XCTAssertNil(ReceiptOCR.merchantCandidate(in: lines),
                     "订单号行不该被当成店名：\(ReceiptOCR.merchantCandidate(in: lines) ?? "nil")")
    }

    /// 店名还在时必须照常认出（别把窗口整体否掉）。
    func testRealMerchantStillRecognized() {
        let lines = ["芙蓉堂·中国菜", "预结单", "NO： YY000102-260514-0003", "品项费： 697.00"]
        XCTAssertEqual(ReceiptOCR.merchantCandidate(in: lines), "芙蓉堂·中国菜")
    }

    /// 编号判定的三条判据各自可失败。
    func testIdentifierShapeHeuristics() {
        // ① 4 位以上连续数字（订单号/电话/门牌）
        XCTAssertTrue(ReceiptOCR.looksLikeIdentifier("NO： YY000102-260514-0003"))
        XCTAssertTrue(ReceiptOCR.looksLikeIdentifier("11260922190803539300034"))
        // ② 编号前缀
        XCTAssertTrue(ReceiptOCR.looksLikeIdentifier("No. 12345"))
        XCTAssertTrue(ReceiptOCR.looksLikeIdentifier("#A12"))
        // ③ ASCII 字母为主且带数字 = 代号
        XCTAssertTrue(ReceiptOCR.looksLikeIdentifier("SHOP-A1"))
        // 反例：正常店名、纯英文店名、带单数字的店名都不该被误判
        XCTAssertFalse(ReceiptOCR.looksLikeIdentifier("芙蓉堂·中国菜"))
        XCTAssertFalse(ReceiptOCR.looksLikeIdentifier("川味小馆（建国路店）"))
        XCTAssertFalse(ReceiptOCR.looksLikeIdentifier("STARBUCKS COFFEE"))
        XCTAssertFalse(ReceiptOCR.looksLikeIdentifier("7-11 便利店"))
    }
}
