import XCTest
import Foundation
import YuzhangFinance
@testable import YuzhangProduct

/// 小票版式的**宽覆盖面语料**（第 44 轮建的，现已常驻）。
///
/// 方法（项目一贯做法）：先把真实的版式变体铺开，让一次运行列出**所有**偏差，再批量修。
/// 每个用例的期望值都是"顾客这次实际付掉的钱"，并写明口径依据；拿不准的标 nil 只观察。
///
/// 覆盖的版式变体：标签与金额同行 / 分作两行（金额在前、在后）/ 无汇总区只列明细 /
/// 六列表格 + 分区表头 / 折扣与抹零链 / 服务费与税费 / 定金与补差价 / 卡扣与押金 /
/// 券全额抵扣 / 英文小票 / 外币 / 千分位与全角标点 / 最小金额 /
/// 以及"看着像金额但不是"的对抗项（订单号、电话、门牌号、人数、打印工号）。
final class ReceiptLayoutCorpusTests: XCTestCase {

    struct Case {
        let name: String
        let lines: [String]
        let expected: Int64?
        let why: String
    }

    private let corpus: [Case] = [
        // —— 汇总区：标签与金额同行 ——
        Case(name: "五行齐全·整数收款",
             lines: ["川味小馆", "品项费 697.00", "应收： 697.00", "优惠： 88.00",
                     "实收： 609.00", "收款： 609.00", "找零： 0.00"],
             expected: 60_900, why: "实收=真正收到的钱"),
        Case(name: "现金支付·有找零",
             lines: ["小馆", "应收： 100.00", "实收： 100.00", "收款： 200.00", "找零： 100.00"],
             expected: 10_000, why: "收款 200 是付出的现金、找零 100 退回，实际消费 100"),
        Case(name: "抹零",
             lines: ["小馆", "应收： 45.80", "实收： 45.00", "抹零： 0.80"],
             expected: 4_500, why: "抹零后实际收到 45.00"),
        Case(name: "服务费另计",
             lines: ["小馆", "小计： 200.00", "服务费： 20.00", "应收： 220.00", "实收： 220.00"],
             expected: 22_000, why: "服务费是真实支出"),
        Case(name: "只有合计与实付",
             lines: ["小馆", "合计： 128.00", "优惠： -10.00", "实付： 118.00"],
             expected: 11_800, why: "实付"),
        Case(name: "会员价负数穿插（烧烤版式）",
             lines: ["菜品原价 233.20", "会员价 -15.30", "应付金额 217.90"],
             expected: 21_790, why: "应付=原价−会员价"),
        Case(name: "增值税另列",
             lines: ["小馆", "金额： 100.00", "税额： 6.00", "价税合计： 106.00", "实收： 106.00"],
             expected: 10_600, why: "价税合计才是付出的总额"),
        Case(name: "定金抵扣（本次只付尾款）",
             lines: ["小馆", "总消费： 500.00", "定金： 100.00", "本次应付： 400.00", "实收： 400.00"],
             expected: 40_000, why: "今天实际付出 400（定金早已单记）"),
        Case(name: "折扣率",
             lines: ["小馆", "原价： 200.00", "8折", "实收： 160.00"],
             expected: 16_000, why: "实收"),
        Case(name: "千分位与货币符号",
             lines: ["小馆", "合计 ￥1,280.00", "实收 ￥1,280.00"],
             expected: 128_000, why: "解析要能去千分位与符号"),
        Case(name: "全角冒号与空格",
             lines: ["小馆", "实收 ：  609.00"],
             expected: 60_900, why: "全角标点不该影响取值"),
        Case(name: "最小金额",
             lines: ["小馆", "合计 0.01"],
             expected: 1, why: "1 分也是钱"),

        // —— 汇总区：标签与金额分作两行 ——
        Case(name: "分两行·金额在标签之前（百度版式）",
             lines: ["优惠信息", "88.00", "赠送优惠", "697.00", "应收：", "88.00",
                     "优惠：", "609.00", "实收：", "0.00", "收款：", "-609.00", "找零："],
             expected: 60_900, why: "按算术自洽认实收"),
        Case(name: "分两行·金额在标签之后",
             lines: ["小馆", "应收：", "697.00", "优惠：", "88.00", "实收：", "609.00"],
             expected: 60_900, why: "顺序配对取实收"),
        Case(name: "分两行·无优惠",
             lines: ["小馆", "应收：", "128.00", "实收：", "128.00"],
             expected: 12_800, why: "实收 128"),

        // —— 没有汇总区 ——
        Case(name: "只有明细（无合计）",
             lines: ["小馆", "宫保鸡丁 38.00", "水煮牛肉 68.00", "米饭 4.00"],
             expected: 11_000, why: "明细求和 110"),
        Case(name: "明细·菜名与单价分两行（百度版式）",
             lines: ["小馆", "宫保鸡丁", "38.00", "水煮牛肉", "68.00", "米饭", "4.00"],
             expected: 11_000, why: "合成后求和 110"),
        Case(name: "无小数的价格（个别 POS）",
             lines: ["小馆", "宫保鸡丁 38", "水煮牛肉 68", "合计 106"],
             expected: 10_600, why: "合计 106"),

        // —— 六列表格 + 分区表头（真实版式）——
        Case(name: "六列表格·碎片行",
             lines: ["品项 数量 单位 单价 小计 注", "凉菜", "捞汁河虾仁空心1.00 例 58.00 58.00",
                     "热菜", "白灼西兰苔 1.00 例 48.00 48.00", "面点", "米饭 2.00 位 5.00 10.00",
                     "应收： 116.00", "实收： 116.00"],
             expected: 11_600, why: "以实收为准，别被碎片行加成其他数"),
        Case(name: "分区表头没有金额",
             lines: ["小馆", "凉菜 58.00", "热菜", "面点", "酒水", "合计 58.00"],
             expected: 5_800, why: "表头不是菜品"),

        // —— 外币 / 英文小票 ——
        Case(name: "英文小票 TOTAL 与 PAID",
             lines: ["COFFEE HOUSE", "TOTAL 128.00", "PAID 118.00"],
             expected: 11_800, why: "PAID 才是实付；TOTAL 是总额"),
        Case(name: "外币小票",
             lines: ["CAFE", "TOTAL USD 12.34", "PAID USD 12.34"],
             expected: nil, why: "只看会不会挑出 1234 分（币种另行处理）"),

        // —— 券 / 抵扣的边界 ——
        Case(name: "团购券全额抵扣",
             lines: ["小馆", "应收： 300.00", "团购券： 300.00", "实付： 0.00"],
             expected: nil, why: "观察：实付 0 时会不会取成 300"),

        // —— 对抗：看起来像金额但不是 ——
        Case(name: "只有订单号与电话",
             lines: ["小馆", "订单号 20261010123456", "电话 13800001111", "合计 45.00"],
             expected: 4_500, why: "长数字串不是金额"),
        Case(name: "门牌号与人数",
             lines: ["小馆", "地址：东长安街660号", "人数：3", "合计 45.00"],
             expected: 4_500, why: "门牌号/人数不是金额"),
        Case(name: "打印次数与工号",
             lines: ["小馆", "打印人：008-安相相 打印次数：第1次打印", "合计 45.00"],
             expected: 4_500, why: "工号/次数不是金额"),

        // —— 第二批：折扣/抹零链、卡扣、押金、退货、OCR 错字 ——
        Case(name: "折扣+抹零链",
             lines: ["小馆", "应收： 100.00", "折扣： -10.00", "抹零： -0.50", "实收： 89.50"],
             expected: 8_950, why: "实收=折后抹零的实际收款"),
        Case(name: "找零为正（先收整再找）",
             lines: ["小馆", "应收： 100.00", "实收： 100.00", "收款： 105.00", "找零： 5.00"],
             expected: 10_000, why: "消费仍是 100，找零 5 已经退回"),
        Case(name: "会员卡余额抵扣",
             lines: ["小馆", "本次消费： 128.00", "卡内余额： 500.00", "卡扣： 128.00", "实付： 0.00"],
             expected: nil, why: "观察：卡扣全额抵扣时会不会取成 500（余额）"),
        Case(name: "押金与退还",
             lines: ["小馆", "押金： 100.00", "消费： 68.00", "退还押金： -32.00"],
             expected: nil, why: "观察：这单实际净支出应是 68"),
        Case(name: "退货负数总额",
             lines: ["小馆", "退货", "合计： -128.00"],
             expected: nil, why: "观察：负数总额会被怎么处理（退款另有类型）"),
        Case(name: "OCR 错字标签（实收→实枚）",
             lines: ["小馆", "应收： 697.00", "优惠： 88.00", "实枚： 609.00"],
             expected: 60_900, why: "错字标签也要能靠算术认出来"),
        Case(name: "合计读花成合什",
             lines: ["小馆", "宫保鸡丁 38.00", "水煮牛肉 68.00", "合什 106.00"],
             expected: 10_600, why: "读花的合计行不能把总额再加一遍（96→106）"),
        Case(name: "补差价",
             lines: ["小馆", "原单： 200.00", "补差价： 20.00", "实收： 20.00"],
             expected: 2_000, why: "本次只补了 20"),
        Case(name: "套餐价与组成项",
             lines: ["小馆", "套餐A 88.00", "  含：汉堡 45.00", "  含：薯条 25.00", "合计 88.00"],
             expected: 8_800, why: "以套餐合计为准，别把组成项重复相加"),
        Case(name: "茶位费与餐巾纸",
             lines: ["小馆", "菜金： 300.00", "茶位费： 12.00", "餐巾纸： 1.00", "实收： 313.00"],
             expected: 31_300, why: "这些附加费是真实支出"),
        Case(name: "电话号伪装成大数字",
             lines: ["小馆", "客服电话 4008208820", "合计 45.00"],
             expected: 4_500, why: "10 位数字串不是金额"),
        Case(name: "时间戳放在尾部",
             lines: ["小馆", "合计 45.00", "打印时间：2026/09/22 19:46:47"],
             expected: 4_500, why: "日期时间整段剔除"),
        Case(name: "单价×数量与小计不一致（以合计为准）",
             lines: ["小馆", "啤酒 5.00 3 15.00", "合计 15.00"],
             expected: 1_500, why: "以合计为准"),
        Case(name: "只有小计（服务台小票）",
             lines: ["小馆", "鸭脖 32.00", "藕片 18.00", "小计 50.00"],
             expected: 5_000, why: "小计即总额"),
        Case(name: "实收大于应收（小费/含服务费）",
             lines: ["小馆", "应收： 100.00", "实收： 110.00"],
             expected: 11_000, why: "实收才是付出"),
    ]

    /// 一次性检查全部版式：任何一条偏差都会带着"得到什么/期望什么/口径依据"报出来。
    func testEveryLayoutYieldsTheActuallyPaidAmount() {
        var deviations: [String] = []
        var unknown: [String] = []
        for item in corpus {
            let total = ReceiptOCR.extractTotal(in: item.lines)
            if let expected = item.expected {
                if total?.amountMinor != expected {
                    deviations.append(
                        "✘ \(item.name)：得到 \(total.map { "\($0.amountMinor)（\($0.keyword)）" } ?? "nil")，"
                        + "期望 \(expected)  ← \(item.why)"
                    )
                }
            } else {
                unknown.append("· \(item.name)：得到 \(total.map { "\($0.amountMinor)（\($0.keyword)）" } ?? "nil")  ← \(item.why)")
            }
        }
        print("===== 偏差 \(deviations.count)/\(corpus.filter { $0.expected != nil }.count) =====")
        for line in deviations { print(line) }
        print("===== 观察项 =====")
        for line in unknown { print(line) }
        XCTAssertTrue(deviations.isEmpty, "版式语料出现偏差：\n" + deviations.joined(separator: "\n"))
    }

    /// 券/卡全额抵扣（票面写着「实付 0.00」）时，**绝不能静默给一个数**：
    /// 真实支出是 0（或早先买券的那笔），静默记成 300 会与那笔重复。
    /// 现在的行为：仍给出票面总额作为**待确认**值，但强制低置信 + 请求核对。
    func testFullyCoveredByVoucherIsFlaggedForReview() {
        let total = ReceiptOCR.extractTotal(in: ["小馆", "应收： 300.00", "团购券： 300.00", "实付： 0.00"])
        XCTAssertNotNil(total)
        XCTAssertEqual(total?.confidence, .low, "票面写着实付 0，不能给高置信")
        XCTAssertTrue(total?.mismatch == true, "必须标为需要核对")
    }

    /// 券抵扣票在**带字高**（设备端真实情况）时也必须如实提示核对。
    /// 曾经的错法：`实付： 0.00` 那一行去"最大字号金额"那里借了 300，
    /// 界面显示成「识别依据：实付 ¥300」且高置信——与票面写的 0 直接矛盾。
    func testVoucherReceiptWithHeightsStaysHonest() {
        let lines = ["小馆·家常菜", "品项费： 300.00", "应收： 300.00", "团购券： 300.00", "实付： 0.00"]
        // 让「品项费 300.00」成为票面最大字号金额（复刻设备端的强调信号）
        let heights: [Double] = [0.02, 0.06, 0.02, 0.02, 0.02]
        let total = ReceiptOCR.extractTotal(in: lines, heights: heights, amountHeights: heights)
        XCTAssertNotEqual(total?.keyword, "实付", "票面写着实付 0，不该报成「实付 300」")
        XCTAssertEqual(total?.confidence, .low, "实际：\(String(describing: total))")
        XCTAssertTrue(total?.mismatch == true, "必须请用户核对")
    }

    /// 反面：刷卡小票上的「收款： -609.00」（负数）**不该**被当成"全额抵扣"去请求核对。
    func testCardPaymentNegativeCollectionIsNotFlaggedAsVoucher() {
        let total = ReceiptOCR.extractTotal(in: ["小馆", "应收： 697.00", "优惠： 88.00",
                                                 "实收： 609.00", "收款： -609.00"])
        XCTAssertEqual(total?.amountMinor, 60_900)
        // 注意：这张票确实有 88 元优惠，所以 mismatch 本来就该是 true（"实付与合计不一致"）。
        // 这里要验的是：它**没有**被"实付 0"那条规则降成 low。
        XCTAssertNotEqual(total?.confidence, .low,
                          "实收读得明明白白，不该因为收款是负数就降级：\(String(describing: total))")
    }

    /// 参考性数字（余额/原单/押金）不进明细求和、也不抬高"票面最大金额"。
    func testReferenceNumbersAreNotSpending() {
        // 卡内余额 500 不是消费：整单实际是 128 的卡扣
        let card = ReceiptOCR.extractTotal(in: ["小馆", "本次消费： 128.00", "卡内余额： 500.00",
                                                "卡扣： 128.00", "实付： 0.00"])
        XCTAssertEqual(card?.amountMinor, 12_800, "实际：\(String(describing: card))")

        // 原单 200 不是本单消费：这单只补了 20
        let topUp = ReceiptOCR.extractTotal(in: ["小馆", "原单： 200.00", "补差价： 20.00", "实收： 20.00"])
        XCTAssertEqual(topUp?.amountMinor, 2_000, "实际：\(String(describing: topUp))")

        // 押金 100 不是消费：净支出 68
        let deposit = ReceiptOCR.extractTotal(in: ["小馆", "押金： 100.00", "消费： 68.00", "退还押金： -32.00"])
        XCTAssertEqual(deposit?.amountMinor, 6_800, "实际：\(String(describing: deposit))")
    }

    /// 标签被 OCR 读错（实收→实枚）时，靠**算术自洽**仍要取到实收。
    func testMisreadPaidLabelIsRecoveredByArithmetic() {
        let total = ReceiptOCR.extractTotal(in: ["小馆", "应收： 697.00", "优惠： 88.00", "实枚： 609.00"])
        XCTAssertEqual(total?.amountMinor, 60_900, "实际：\(String(describing: total))")
        XCTAssertEqual(total?.keyword, "汇总区（应收−优惠）")
        XCTAssertNotEqual(total?.amountMinor, 69_700, "不能退回折扣前的应收")
    }

    /// 英文小票：TOTAL 是总额、PAID 才是实付。
    func testEnglishReceiptPrefersPaidOverTotal() {
        let total = ReceiptOCR.extractTotal(in: ["COFFEE HOUSE", "TOTAL 128.00", "PAID 118.00"])
        XCTAssertEqual(total?.amountMinor, 11_800, "实际：\(String(describing: total))")
    }
}
