import XCTest
import os
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

/// Model Router 冻结决策表（docs/01 §8）+ 管理操作不变量。
final class ModelRouterTests: XCTestCase {
    private func ctx(
        sufficient: Bool = false, length: Int = 10, numbers: Bool = true,
        multi: Bool = false, cloud: Bool = true, onDevice: Bool = true
    ) -> RouteContext {
        RouteContext(localConfidenceSufficient: sufficient, inputLength: length,
                     containsNumbers: numbers, multiClause: multi,
                     cloudEnabled: cloud, onDeviceAvailable: onDevice)
    }
    private func route(_ sufficient: Bool, cloud: Bool, onDevice: Bool) -> ModelTier {
        ModelRouter.route(ctx(sufficient: sufficient, cloud: cloud, onDevice: onDevice))
    }

    /// 冻结决策表：规则达标 → 本地；复杂 → 端侧优先；端侧不可用且开启云端 → 云端；其余本地兜底。
    func testDecisionTable() {
        XCTAssertEqual(route(true, cloud: true, onDevice: true), .localRules)
        XCTAssertEqual(route(false, cloud: true, onDevice: true), .onDevice)
        XCTAssertEqual(ModelRouter.route(ctx(sufficient: false, length: 20, cloud: true, onDevice: false)), .cloud, "长复杂输入 + 云端开启 → 云端")
        XCTAssertEqual(route(false, cloud: false, onDevice: false), .localRules, "未开启云端 → 本地兜底（INV-18）")
    }

    /// **短输入不该被静默拒绝在云端之外**。
    ///
    /// 原表里有 `inputLength > 12` 才走云端。「昨天那个东西」只有 6 个字，
    /// 却正是本地解析不出、最需要补全的一句——旧表会让它**静默退回本地**，
    /// 用户看到的只是"AI 没反应"。阈值按规格属于不冻结项，已改为：
    /// 只要用户开了云端且端侧不可用，就让云端兜住这一层。
    func testShortInputStillReachesCloudWhenEnabled() {
        XCTAssertEqual(
            ModelRouter.route(ctx(sufficient: false, length: 6, cloud: true, onDevice: false)),
            .cloud, "短输入但本地没解析出来、用户也开了云端 → 该问云端"
        )
        XCTAssertEqual(
            ModelRouter.route(ctx(sufficient: false, length: 6, cloud: false, onDevice: false)),
            .localRules, "没开云端 → 本地兜底（INV-18）"
        )
    }

    func testComplexitySignals() {
        let signals = ModelRouter.complexitySignals(for: "中午和同事吃火锅，AA后付了140")
        XCTAssertEqual(signals.length, 17)
        XCTAssertTrue(signals.numbers)
        XCTAssertTrue(signals.multiClause)
        let simple = ModelRouter.complexitySignals(for: "咖啡 35")
        XCTAssertFalse(simple.multiClause)
    }

    // MARK: 决策表**真的在生产路径上生效**（此前 ModelRouter 零引用）

    /// 记录被调用过的层名，用来证明路由决策被尊重，而不是"按固定顺序挨个试"。
    private final class TierSpy: LLMGateway, @unchecked Sendable {
        private let state = OSAllocatedUnfairLock<[String]>(initialState: [])
        private let payload: LLMExtractionResponse?
        init(payload: LLMExtractionResponse?) { self.payload = payload }
        func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
            state.withLock { $0.append(request.model.provider) }
            guard let payload, let value = payload as? T else { throw LLMGatewayError.providerUnavailable }
            return value
        }
        var calls: [String] { state.withLock { $0 } }
    }

    /// 端侧可用 → 走端侧，**云端一次都不该被调用**（免费/离线/私有优先）。
    ///
    /// 断言用 `note` 而不是 `merchant`：本地规则引擎**总会**给出一个 merchant
    /// （把输入自身当店名），而 `merge` 的职责就是"只填本地为 nil 的字段"——
    /// 所以云端永远不该覆盖它。`note` 只在出现 AA/折扣这类语义时才有，本地这里为空，
    /// 用它才能证明"补全真的生效了"。
    func testOnDevicePreferredAndCloudNotCalled() async {
        let onDevice = TierSpy(payload: LLMExtractionResponse(category: "餐饮"))
        let cloud = TierSpy(payload: LLMExtractionResponse(category: "购物"))
        // 把阈值抬到 0.99：保证本地置信度必然"不足"，从而走到路由/补全那一段
        // （用默认阈值会依赖本地解析器的评分细节，测试会变得脆弱——别测那个）。
        let agent = TransactionAgent(
            gateway: cloud, config: NLParserConfig(cloudThreshold: 0.99), onDeviceGateway: onDevice
        )
        let result = await agent.extract("昨天那个东西")
        XCTAssertEqual(onDevice.calls, ["on-device"], "端侧可用时应只问端侧")
        XCTAssertTrue(cloud.calls.isEmpty, "云端不该被调用：\(cloud.calls)")
        XCTAssertEqual(result.category, "餐饮", "端侧结果应当被合并进来（不是云端的「购物」）")
    }

    /// 端侧不可用且用户开了云端 → 走云端，且**补全结果真的被合并**。
    ///
    /// 用 `category` 断言：本地解析器对任何输入都会给 merchant/note 兜底（`merge` 因此
    /// 永远不会覆盖它们——那是正确行为），而「那个东西」这类句子本地**给不出分类**，
    /// 只有云端能补。这样才既证明"云端被调用"又证明"merge 生效"。
    ///
    /// 注意：**不能**用没有数字的输入去验证"云端补的金额被采纳"——
    /// 证据门槛会正当地拒绝它（见 `testCloudAmountNeedsEvidenceInInput`）。
    func testCloudUsedWhenOnDeviceUnavailable() async {
        let local = ChineseRuleParser.parse("昨天那个东西").extraction
        XCTAssertNil(local.category, "前置条件：本地给不出分类，云端才有可填的空间")
        let cloud = TierSpy(payload: LLMExtractionResponse(category: "购物"))
        let agent = TransactionAgent(gateway: cloud, config: NLParserConfig(cloudThreshold: 0.99))
        let result = await agent.extract("昨天那个东西")
        XCTAssertEqual(cloud.calls, ["cloud"])
        XCTAssertEqual(result.category, "购物", "云端补的分类必须被合并进来")
    }

    /// 金额的证据门槛在**端到端路由**上也生效：用户没说数字 → 云端金额被丢弃。
    func testCloudAmountNeedsEvidenceInInput() async {
        let cloud = TierSpy(payload: LLMExtractionResponse(amountMinor: 3_500, currency: "CNY"))
        let agent = TransactionAgent(gateway: cloud, config: NLParserConfig(cloudThreshold: 0.99))

        let noNumber = await agent.extract("星巴克")
        XCTAssertEqual(cloud.calls, ["cloud"], "路由照常问云端")
        XCTAssertNil(noNumber.amount, "但金额没有证据 → 不采纳（INV-02）")

        let withNumber = await agent.extract("星巴克 35")
        XCTAssertEqual(withNumber.amount?.minorUnits, 3_500, "用户说过 35 → 可采纳")
    }

    /// 端侧失败 → 回落云端；云端也失败 → 本地结果兜底（INV-18）。
    func testFallsBackFromOnDeviceToCloudThenLocal() async {
        let local = ChineseRuleParser.parse("昨天那个东西").extraction
        let brokenOnDevice = TierSpy(payload: nil)                       // 抛 providerUnavailable
        let cloud = TierSpy(payload: LLMExtractionResponse(category: "购物"))
        let agent = TransactionAgent(
            gateway: cloud, config: NLParserConfig(cloudThreshold: 0.99), onDeviceGateway: brokenOnDevice
        )
        let result = await agent.extract("昨天那个东西")
        XCTAssertEqual(brokenOnDevice.calls, ["on-device"])
        XCTAssertEqual(cloud.calls, ["cloud"], "端侧失败必须回落云端")
        XCTAssertEqual(result.category, "购物")

        let allBroken = await TransactionAgent(
            gateway: TierSpy(payload: nil), config: NLParserConfig(cloudThreshold: 0.99),
            onDeviceGateway: TierSpy(payload: nil)
        ).extract("昨天那个东西")
        XCTAssertEqual(allBroken.category, local.category, "全都不可用 → 与本地基线一致，不编造")
        XCTAssertNil(allBroken.amount, "不能凭空空想出金额")
    }

    /// 用户没开云端且端侧不可用 → 一次模型调用都不发生（本地兜底）。
    func testNoGatewayMeansNoModelCall() async {
        let local = ChineseRuleParser.parse("昨天那个东西").extraction
        let agent = TransactionAgent(gateway: nil, config: NLParserConfig(cloudThreshold: 0.99))
        let result = await agent.extract("昨天那个东西")
        XCTAssertEqual(result.note, local.note)
        XCTAssertNil(result.amount, "本地兜底不编造金额")
    }
}
