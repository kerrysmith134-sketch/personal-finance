import XCTest
import YuzhangAI
import YuzhangShared
import YuzhangData
import YuzhangDomain
@testable import YuzhangFinance

/// 升级 1（三层路由）+ 升级 2（支付宝/微信账单适配器）验收。
final class UpgradeTests: XCTestCase {
    private let cny = CurrencyCode.cny

    // MARK: 升级 1 · 三层路由

    /// 端层失败 → 云层接管；两层都挂 → 本地兜底（INV-18）。
    func testThreeTierOnDeviceThenCloudFallback() async {
        let onDevice = MockLLMGateway() // 空 → unavailable
        let cloud = MockLLMGateway()
        let agent = TransactionAgent(gateway: cloud, config: NLParserConfig(cloudThreshold: 0.99), onDeviceGateway: onDevice)
        let extraction = await agent.extract("买了个东西 45")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500, "端层失败后云层也未命中 → 本地兜底")
    }

    /// 端层命中（Foundation Models）→ 不再调用云层（成本与隐私优先）。
    func testThreeTierOnDeviceWins() async {
        final class CloudProbe: LLMGateway, @unchecked Sendable {
            nonisolated(unsafe) var called = false
            func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
                called = true
                throw LLMGatewayError.providerUnavailable
            }
        }
        let onDevice = MockLLMGateway()
        onDevice.register(type: LLMExtractionResponse.self) { _ in
            LLMExtractionResponse(amountMinor: nil, currency: nil, merchant: "端侧补全商户",
                                  category: "数码", type: "expense", note: nil, confidence: 0.85)
        }
        let cloud = CloudProbe()
        let agent = TransactionAgent(gateway: cloud, config: NLParserConfig(cloudThreshold: 0.99), onDeviceGateway: onDevice)
        let extraction = await agent.extract("45 块")
        // 本地 nil 的字段（分类）由端层补全；端层命中后云层不得被调用
        XCTAssertEqual(extraction.category, "数码")
        XCTAssertFalse(cloud.called, "端层命中后不得调用云层")
    }

    func testThreeTierBothFailFallsBackToLocal() async {
        let agent = TransactionAgent(
            gateway: MockLLMGateway(),
            config: NLParserConfig(cloudThreshold: 0.99),
            onDeviceGateway: MockLLMGateway()
        )
        let extraction = await agent.extract("买了个东西 45")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500)
    }

    /// FoundationModelsProvider：不可用探测 → providerUnavailable（老设备路径）。
    func testFMProviderUnavailablePath() async {
        let provider = FoundationModelsProvider(availabilityProbe: { false })
        do {
            _ = try await provider.generate(request: StructuredLLMRequest<LLMExtractionResponse>(
                promptVersion: "v1", schemaVersion: "s1", systemPrompt: "s", userContent: "咖啡 35",
                model: ModelDescriptor(provider: "fm", model: "on-device")
            ))
            XCTFail("不可用时应抛错")
        } catch { /* 预期 */ }
    }

    // MARK: 升级 2 · 账单适配器

    private let alipayCSV = """
    支付宝交易记录明细查询
    账号:[xxx***@qq.com]
    起始日期:[2026-09-01 00:00:00]
    --------------------------------------------
    交易号,商家订单号,交易创建时间,付款时间,最近修改时间,交易来源地,类型,交易对方,商品名称,金额（元）,收/支,交易状态
    2026090112345678,PO20260901,2026-09-01 12:00:00,2026-09-01 12:00:01,2026-09-01 12:00:02, OTHERS ,交易,星巴克,拿铁,35.00,支出,交易成功
    2026090287654321,PO20260902,2026-09-02 08:00:00,2026-09-02 08:00:01,2026-09-02 08:00:02, OTHERS ,交易,美团,外卖,42.50,支出,交易成功
    2026090300000000,PO20260903,2026-09-03 08:00:00,,,                    ,交易,某商店,充值卡,100.00,不计收支,交易成功
    2026090400000000,PO20260904,2026-09-04 08:00:00,2026-09-04 08:00:01,2026-09-04 08:00:02, OTHERS ,交易,某平台,订单,60.00,支出,交易关闭
    """

    private let wechatCSV = """
    微信支付账单明细,,,,,,,
    微信昵称：test,,,,,,,
    起始时间：[2026-09-01 00:00:00] 终止时间：[2026-09-30 23:59:59],,,,,,,
    --------------------------------------------,,,,,,,
    交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
    2026-09-05 18:30:00,商户消费,瑞幸咖啡,生椰拿铁,支出,15.90,零钱,支付成功,1000100101,Mer20260905,/
    2026-09-06 09:00:00,微信红包,张三,红包,收入,88.00,零钱,已存入零钱,1000100102,Mer20260906,/
    """

    func testBillDetection() {
        XCTAssertEqual(BillImporter.parse(text: alipayCSV).platform, "alipay")
        XCTAssertEqual(BillImporter.parse(text: wechatCSV).platform, "wechat")
        XCTAssertNil(BillImporter.parse(text: "随便什么内容").platform)
    }

    func testAlipayParseFilters() {
        let (rows, errors, platform) = BillImporter.parse(text: alipayCSV)
        XCTAssertEqual(platform, "alipay")
        // 第 25 轮改：跳过的行**必须报出来**（此前静默丢弃，用户少了几笔也不知道）。
        // 这里两条：交易关闭 + 不计收支。
        XCTAssertEqual(errors.count, 2, "跳过的行要连原因一起报：\(errors.map { $0.reason })")
        XCTAssertTrue(errors.contains { $0.reason.contains("不计收支") }, "\(errors.map { $0.reason })")
        XCTAssertTrue(errors.contains { $0.reason.contains("交易关闭") }, "\(errors.map { $0.reason })")
        XCTAssertEqual(rows.count, 2, "不计收支 + 交易关闭 必须跳过")
        XCTAssertEqual(rows.first?.amountMinor, 3_500)
        XCTAssertEqual(rows.first?.type, .expense)
        XCTAssertEqual(rows.first?.merchantName, "拿铁")
        XCTAssertEqual(rows.first?.note, "对方: 星巴克")
    }

    func testWechatParseAndRefundDirection() {
        let (rows, _, platform) = BillImporter.parse(text: wechatCSV)
        XCTAssertEqual(platform, "wechat")
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first?.amountMinor, 1_590)
        XCTAssertEqual(rows.last?.type, .income, "微信红包是收入")
    }

    /// 幂等键跨导入稳定：同一交易号二次导入零新增。
    func testBillImportIdempotent() async throws {
        let store = try YuzhangData.LedgerStore(inMemory: true)
        _ = try await store.createAccount(name: "现金", type: .cash, currency: .cny, isDefault: true)
        let (rows, _, _) = BillImporter.parse(text: alipayCSV)
        let first = try await CSVImporter.confirm(rows: rows, ledger: store, merchants: store, categories: store)
        XCTAssertEqual(first.imported, 2)
        let second = try await CSVImporter.confirm(rows: rows, ledger: store, merchants: store, categories: store)
        XCTAssertEqual(second.imported, 0, "同一交易号重导入零新增")
        let finalCount = try await store.fetchTransactions().count
        XCTAssertEqual(finalCount, 2)
    }

    func testStableUUIDDeterministic() {
        XCTAssertEqual(stableUUID(from: "bill:alipay:123"), stableUUID(from: "bill:alipay:123"))
        XCTAssertNotEqual(stableUUID(from: "bill:alipay:123"), stableUUID(from: "bill:alipay:456"))
    }
}
