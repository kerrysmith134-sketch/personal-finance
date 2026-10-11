import XCTest
import Foundation
import YuzhangDomain
@testable import YuzhangFinance

/// 第 25 轮 TDD：**支付宝/微信真实导出格式的语料**。
///
/// 真实文件有前导说明行、全角括号列名、"不计收支"、交易关闭、带逗号的商品名。
/// 两条最要紧的性质：① 该记的都要记上（金额/方向/时间对）；② **跳过的行必须报出来**——
/// 静默丢行等于"少了几笔钱，用户还不知道"。
final class BillImportRealisticCorpusTests: XCTestCase {

    private let alipay = """
    支付宝交易记录明细查询
    账号:[test@example.com]
    起始日期:[2026-10-01 00:00:00]    终止日期:[2026-10-31 23:59:59]
    ----------------------------------交易记录明细列表------------------------------------
    交易号,商家订单号,交易创建时间,付款时间,最近修改时间,交易来源地,类型,交易对方,商品名称,金额（元）,收/支,交易状态,服务费（元）,成功退款（元）,备注,资金状态
    2026100122001,MF001,2026-10-01 12:30:45,2026-10-01 12:31:00,2026-10-01 12:31:00,支付宝网站,即时到账交易,星巴克咖啡,拿铁大杯,35.00,支出,交易成功,0.00,0.00,,已支出
    2026100222002,MF002,2026-10-02 08:10:00,2026-10-02 08:10:00,2026-10-02 08:10:00,支付宝网站,即时到账交易,滴滴出行,快车,26.00,支出,交易成功,0.00,0.00,,已支出
    2026100322003,MF003,2026-10-03 20:00:00,2026-10-03 20:00:00,2026-10-03 20:00:00,支付宝网站,即时到账交易,某某公司,工资发放,18000.00,收入,交易成功,0.00,0.00,,已收入
    2026100422004,MF004,2026-10-04 21:00:00,2026-10-04 21:00:00,2026-10-04 21:00:00,支付宝网站,即时到账交易,余额宝,转入,500.00,不计收支,交易成功,0.00,0.00,,资金转移
    2026100522005,MF005,2026-10-05 21:00:00,2026-10-05 21:00:00,2026-10-05 21:00:00,支付宝网站,即时到账交易,某商户,已关闭的订单,99.00,支出,交易关闭,0.00,0.00,,已关闭
    2026100622006,MF006,2026-10-06 21:00:00,2026-10-06 21:00:00,2026-10-06 21:00:00,支付宝网站,即时到账交易,某商户,退款商品,50.00,支出,退款成功,0.00,50.00,,已退款
    """

    private let wechat = """
    微信支付账单明细
    微信昵称:[测试用户]
    起始时间:[2026-10-01 00:00:00] 终止时间:[2026-10-31 23:59:59]
    导出类型:[全部]
    ----------------------微信支付账单明细列表--------------------
    交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
    2026-10-01 12:30:45,商户消费,麦当劳,"双层堡,可乐",支出,¥42.50,零钱,支付成功,420000123420261001,MF3001,
    2026-10-02 19:00:00,转账,好友张三,收到的转账,收入,¥200.00,零钱,已存入零钱,420000123420261002,MF3002,
    2026-10-03 10:00:00,商户消费,某超市,日常采购,支出,¥88.00,招商银行(1234),支付成功,420000123420261003,MF3003,
    """

    func testAlipayRealisticFileKeepsTheRightRows() throws {
        let (rows, errors, platform) = BillImporter.parse(text: alipay)
        XCTAssertEqual(platform, "alipay")
        // 该记的：拿铁、滴滴、工资、退款成功（4 行）
        XCTAssertEqual(rows.count, 4, "应记 4 行，实际 \(rows.map { $0.note ?? "" })")
        let amounts = rows.map(\.amountMinor).sorted()
        XCTAssertEqual(amounts, [3_500, 2_600, 5_000, 1_800_000].sorted(), "金额要一一对应")
        XCTAssertTrue(rows.contains { $0.type == .income && $0.amountMinor == 1_800_000 }, "工资是收入")
        XCTAssertTrue(rows.contains { $0.type == .refund && $0.amountMinor == 5_000 }, "退款成功记为退款")
        XCTAssertNil(rows.first { $0.amountMinor == 50_000 }, "不计收支的转账不该入账")
        XCTAssertNil(rows.first { $0.amountMinor == 9_900 }, "交易关闭的订单不该入账")
        // **跳过的行必须报出来**（不计收支 1 行 + 交易关闭 1 行 = 2 行）
        XCTAssertGreaterThanOrEqual(errors.count, 2,
                                    "跳过的行要如实报告，否则用户少了几笔都不知道：\(errors)")
    }

    func testWechatRealisticFileHandlesQuotedComma() throws {
        let (rows, errors, platform) = BillImporter.parse(text: wechat)
        XCTAssertEqual(platform, "wechat")
        // 第一行商品名里带逗号（"双层堡,可乐"）——列不能错位，金额必须还是 ¥42.50
        XCTAssertTrue(rows.contains { $0.amountMinor == 4_250 },
                      "带逗号的字段不该把金额列挤错位：\(rows.map(\.amountMinor))")
        XCTAssertEqual(rows.filter { $0.type == .expense }.count, 2, "两笔消费")
        XCTAssertEqual(rows.filter { $0.type == .income }.count, 1, "收到的转账是收入")
        XCTAssertEqual(rows.count, 3, "三行都要收下")
        _ = errors
    }

    func testUnrecognizedFileReportsWhy() {
        let (rows, errors, platform) = BillImporter.parse(text: "id,type,amount\n1,expense,35")
        XCTAssertTrue(rows.isEmpty)
        XCTAssertNil(platform)
        XCTAssertEqual(errors.first?.reason, "未识别的账单格式")
    }

    /// 幂等：同一份账单导入两次，交易 ID 稳定（跨设备一致），不会变成两笔。
    func testBillNumbersMapToStableIDs() throws {
        let (rows, _, _) = BillImporter.parse(text: alipay)
        let again = BillImporter.parse(text: alipay).rows
        XCTAssertEqual(rows.map(\.id), again.map(\.id), "同一交易号必须映射同一交易 ID")
        XCTAssertEqual(Set(rows.map(\.id)).count, rows.count, "不同交易号不能撞 ID")
    }
}
