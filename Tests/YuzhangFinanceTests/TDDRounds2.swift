import XCTest
import YuzhangDomain
import YuzhangData
import YuzhangShared
@testable import YuzhangFinance

/// TDD 第二战役：换探测面。每轮找真 bug 即修，连续清洁轮后停。
final class TDDRounds2: XCTestCase {
    private let cny = CurrencyCode.cny

    private func amount(_ input: String) -> Int64? {
        ChineseRuleParser.parse(input).extraction.amount?.minorUnits
    }

    /// R1：MoneyCalculator.multiply —— 冻结规格 §八 明确要求（金额×系数，如 FX/税率）。
    func testR1_MoneyMultiplyExists() throws {
        let price = try XCTUnwrap(Money(minorUnits: 1_234, currency: .cny))
        let total = try MoneyCalculator.multiply(price, by: Decimal(string: "3")!)
        XCTAssertEqual(total.minorUnits, 3_702)
        // 舍入：0.5 份
        let half = try MoneyCalculator.multiply(price, by: Decimal(string: "0.5")!)
        XCTAssertEqual(half.minorUnits, 617)
        // multiply 不改变币种（币种转换必须走显式 FX）；负系数拒绝
        XCTAssertEqual(try MoneyCalculator.multiply(price, by: Decimal(1)).currency, .cny)
        XCTAssertThrowsError(try MoneyCalculator.multiply(price, by: Decimal(-1)))
        _ = total
    }

    /// R2：中文数字口语（高频）。「两千」「三千五」。
    func testR2_ChineseNumerals() {
        let expanded = ChineseRuleParser.expandChineseNumerals("房租两千")
        XCTAssertTrue(expanded.contains("2000"), "expand 输出: \(expanded)")
        let directAmount = ChineseRuleParser.parse("房租2000").extraction.amount?.minorUnits
        XCTAssertTrue(directAmount == 200_000, "直接数字: \(directAmount.map(String.init) ?? "nil")")
        XCTAssertEqual(amount("房租两千"), 200_000) // 两千 = 2000 元
        XCTAssertEqual(amount("三千五 买了个包"), 3_500_00)
        XCTAssertEqual(amount("花了五百"), 500_00)
    }
}

/// R3：零小数币种与 FX。
extension TDDRounds2 {
    func testR3_JPYStyleScaling() {
        // JPY 按 minorUnitScale（0 位小数）：12000 日元 = 12,000 minor（不是 ×100 的 1,200,000）
        let parsed = ChineseRuleParser.parse("在日本买了个包 12000 日元")
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 12_000)
        XCTAssertEqual(parsed.extraction.amount?.currency?.rawValue, "JPY")
    }

    func testR3_KRWStyleScaling() {
        // KRW 与 JPY 同为 0 位小数：5000 韩元 = 5,000 minor（不是 ×100 的 500,000）
        let parsed = ChineseRuleParser.parse("在韩国买了 5000 韩元")
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 5_000)
        XCTAssertEqual(parsed.extraction.amount?.currency?.rawValue, "KRW")
    }

    func testR3_MixedCurrencySentence() {
        // 双币种句：取第一个（100 USD）
        let parsed = ChineseRuleParser.parse("买了 100 美元的东西 和 50 欧元的东西")
        XCTAssertEqual(parsed.extraction.amount?.currency?.rawValue, "USD")
        XCTAssertEqual(parsed.extraction.amount?.minorUnits, 10_000)
    }
}

/// R4：账单适配器退款与空字段。
extension TDDRounds2 {
    func testR4_WechatRefundRow() {
        let csv = """
        微信支付账单明细,,,,,,,
        交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
        2026-09-06 09:00:00,退款,某商家,订单退款,/,100.00,/ ,已全额退款,1000100103,MerX,/
        """
        let (rows, _, platform) = BillImporter.parse(text: csv)
        XCTAssertEqual(platform, "wechat")
        XCTAssertEqual(rows.count, 1, "已全额退款应入账为退款")
        XCTAssertEqual(rows.first?.type, .refund)
        XCTAssertEqual(rows.first?.amountMinor, 10_000)
    }

    func testR4_EmptyCounterpartyAndItem() {
        let csv = """
        支付宝交易记录明细查询
        交易号,商家订单号,交易创建时间,付款时间,最近修改时间,交易来源地,类型,交易对方,商品名称,金额（元）,收/支,交易状态
        2026090999999999,POX,2026-09-09 09:00:00,2026-09-09 09:00:01,2026-09-09 09:00:02, OTHERS ,交易,,,88.00,支出,交易成功
        """
        let (rows, errors, _) = BillImporter.parse(text: csv)
        XCTAssertTrue(errors.isEmpty)
        XCTAssertEqual(rows.count, 1)
        XCTAssertNil(rows.first?.merchantName)
    }
}

/// R5：GB18030 解码往返。
extension TDDRounds2 {
    func testR5_GBKDecode() {
        let text = "支付宝交易记录明细查询,交易对方:张三(北京),商品:火锅底料"
        let gbRaw = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gb = String.Encoding(rawValue: gbRaw)
        guard let data = text.data(using: gb) else { return XCTFail("无法编码 GB18030") }
        XCTAssertNil(String(data: data, encoding: .utf8), "GBK 字节流不应是合法 UTF-8（才能触发回落）")
        XCTAssertEqual(BillTextDecoder.decode(data), text)
    }
}

/// R6：日期补充（凌晨/大后天/月初边界）。
extension TDDRounds2 {
    private var r6tz: TimeZone { TimeZone(identifier: "Asia/Shanghai")! }
    private var r6ref: Date {
        var c = Calendar(identifier: .gregorian); c.timeZone = r6tz
        return c.date(from: DateComponents(year: 2026, month: 10, day: 8, hour: 12))!
    }

    func testR6_LateNightWord() {
        // 凌晨是高频口语时段
        let d = DateResolver.resolve(expression: "今天凌晨", reference: r6ref, timeZone: r6tz)
        XCTAssertNotNil(d)
    }

    func testR6_DayAfterTomorrowNight() {
        let d = DateResolver.resolve(expression: "大后天晚上", reference: r6ref, timeZone: r6tz)
        var c = Calendar(identifier: .gregorian); c.timeZone = r6tz
        let comps = c.dateComponents([.month, .day, .hour], from: d!)
        XCTAssertEqual(comps.month, 10); XCTAssertEqual(comps.day, 11); XCTAssertEqual(comps.hour, 20)
    }
}

/// R7：决策/模拟稳健性。
extension TDDRounds2 {
    func testR7_DecisionNoHistory() {
        // 零历史数据 → 数据不足诚实提示而非崩溃
        let answer = DecisionEngine.evaluate(
            question: "能不能买 ¥1,000 的东西",
            transactions: [], accounts: [Account(name: "现金", type: .cash, currency: .cny)],
            recurring: [], constitutionBufferMinor: nil,
            reference: r6ref, currency: .cny, timeZone: r6tz
        )
        XCTAssertFalse(answer.headline.isEmpty)
        XCTAssertTrue(answer.options.contains { $0.isNoAction })
    }
}

/// R8：stableUUID 唯一性（1 万个交易号全唯一 + UUIDv4 格式位）。
extension TDDRounds2 {
    func testR8_StableUUIDUniqueness() {
        var seen = Set<UUID>()
        for i in 0..<10_000 {
            let id = stableUUID(from: "bill:alipay:\(i)")
            XCTAssertFalse(seen.contains(id), "碰撞于 \(i)")
            seen.insert(id)
            let u = id.uuid
            XCTAssertEqual((u.6 >> 4), 0x4, "version nibble")
        }
        XCTAssertEqual(seen.count, 10_000)
    }
}

/// R9：账单 + 手记混合导入不冲突。
extension TDDRounds2 {
    func testR9_BillAndManualCoexist() async throws {
        let store = try YuzhangData.LedgerStore(inMemory: true)
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let p = RecordPipeline(ledger: store, merchants: store, categories: store,
                               clock: FixedClock(Date(timeIntervalSince1970: 1_760_000_000)))
        let draft = try await p.draft(from: "咖啡 35")
        _ = try await p.confirm(draft, rawInput: "咖啡 35", source: .text)

        let billCSV = """
        支付宝交易记录明细查询
        交易号,商家订单号,交易创建时间,付款时间,最近修改时间,交易来源地,类型,交易对方,商品名称,金额（元）,收/支,交易状态
        2026090112345678,PO20260901,2026-09-01 12:00:00,2026-09-01 12:00:01,2026-09-01 12:00:02, OTHERS ,交易,星巴克,拿铁,35.00,支出,交易成功
        2026090287654321,PO20260902,2026-09-02 08:00:00,2026-09-02 08:00:01,2026-09-02 08:00:02, OTHERS ,交易,美团,外卖,42.50,支出,交易成功
        """
        let (rows, _, _) = BillImporter.parse(text: billCSV)
        _ = try await CSVImporter.confirm(rows: rows, ledger: store, merchants: store, categories: store)

        // 手记 1 笔 + 账单 2 笔，互不覆盖
        let totalCount = try await store.fetchTransactions().count
        XCTAssertEqual(totalCount, 3)
        let version = try await store.currentLedgerVersion()
        XCTAssertEqual(version, 3)
    }
}
