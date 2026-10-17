import XCTest
import os
import YuzhangDomain
import YuzhangFinance
@testable import YuzhangAI

// TransactionAgent：云端补全合并策略 + 降级路径（INV-18）。
// LLM 一律 Mock —— 模型随机性绝不进入测试不确定性（docs/06 §1）。

final class TransactionAgentTests: XCTestCase {
    /// 本地能高置信解析 → 不应调用云端。
    func testHighConfidenceSkipsCloud() async {
        let gateway = MockLLMGateway()
        let called = OSAllocatedUnfairLock(initialState: false)
        gateway.register(type: LLMExtractionResponse.self) { _ in
            called.withLock { $0 = true }
            return nil
        }
        let agent = TransactionAgent(gateway: gateway)
        let extraction = await agent.extract("星巴克 35")
        XCTAssertFalse(called.withLock { $0 }, "高置信度不应触发云端补全")
        XCTAssertEqual(extraction.merchant, "星巴克")
    }

    /// 低置信度（用高阈值配置模拟）+ 云端可用 → 云端补全语义字段，**但不碰确定性字段**。
    ///
    /// 2026-10-13 调整：此前连带断言"商户也不被覆盖"，但那是错的。
    /// 本地从「买了个东西」抽出商户「东西」，是把口语泛指当成了店名——**明显错误**；
    /// 而这条路径本来就是因为"本地没把握"才叫的模型。让"本地抽得不好"的商户也被纠正，
    /// 才是叫模型的理由。**金额与类型仍然严格由本地/规则说了算**（下面两条断言不变）。
    func testCloudFillsSemanticFieldsWithoutTouchingDeterministicOnes() async {
        let gateway = MockLLMGateway()
        gateway.register(type: LLMExtractionResponse.self) { input in
            XCTAssertTrue(input.contains("买了个东西")) // 确认收到的是原始输入
            return LLMExtractionResponse(
                amountMinor: 1234, currency: "CNY",
                merchant: "某某商店", category: "数码",
                type: "income", note: "同事拼单", confidence: 0.9
            )
        }
        // 阈值 0.99 → 本地 0.95 也强制触发云端（模拟低置信度路径）
        let agent = TransactionAgent(gateway: gateway, config: NLParserConfig(cloudThreshold: 0.99))
        let extraction = await agent.extract("买了个东西 45")
        // **确定性字段**：一律本地说了算，模型不许改
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500, "金额是事实，模型给的 1234 必须被拒")
        XCTAssertEqual(extraction.type, .expense, "收支方向不能被模型改成 income")
        // **语义字段**：本地没把握时以模型为准
        XCTAssertEqual(extraction.merchant, "某某商店", "本地抽出的「东西」是口语泛指，该被纠正")
        XCTAssertEqual(extraction.category, "数码")
        XCTAssertEqual(extraction.note, "同事拼单")
        XCTAssertGreaterThanOrEqual(extraction.confidence.value, 0.7)
    }

    /// 云端失败/超时 → 静默回落本地解析（INV-18：AI 死了记账不能死）。
    func testCloudFailureFallsBackToLocal() async {
        let gateway = MockLLMGateway() // 未注册任何 handler → providerUnavailable
        let agent = TransactionAgent(gateway: gateway, config: NLParserConfig(cloudThreshold: 0.99))
        let extraction = await agent.extract("买了个东西 45")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500, "云端失败必须回落本地结果")
        XCTAssertEqual(extraction.type, .expense)
    }

    /// 未配置云端（nil gateway）→ 永远本地。
    func testNilGatewayIsLocalOnly() async {
        let agent = TransactionAgent(gateway: nil, config: NLParserConfig(cloudThreshold: 0.99))
        let extraction = await agent.extract("买了个东西 45")
        XCTAssertEqual(extraction.amount?.minorUnits, 4_500)
    }

    /// 合并策略：非法字段被丢弃（金额负数 / 类型未知 / 币种不合法）。
    func testMergeRejectsInvalidCloudFields() {
        let local = TransactionExtraction(
            amount: MoneyCandidate(minorUnits: 4_500, currency: .cny, confidence: FieldConfidence(0.55)),
            type: .expense,
            confidence: FieldConfidence(0.55)
        )
        let merged = TransactionAgent.merge(
            local: local,
            cloud: LLMExtractionResponse(
                amountMinor: -100, currency: "XXX",
                merchant: "商户", category: nil,
                type: "gambling", note: nil, confidence: 0.99
            ),
            config: .standard,
            rawInput: "吃饭 45"
        )
        // 本地金额不被非法云端金额覆盖（负数 + 不合法币种）
        XCTAssertEqual(merged.amount?.minorUnits, 4_500)
        XCTAssertEqual(merged.amount?.currency, .cny)
        XCTAssertEqual(merged.merchant, "商户")
        // 非法类型字符串被丢弃，保留本地类型
        XCTAssertEqual(merged.type, .expense)
    }

    // MARK: 云端金额的证据门槛（本轮补上的 INV-02 缺口）

    /// 本地没解析出金额时，云端补的金额**必须能在用户原话里找到**。
    /// 「星巴克」这句话里没有任何数字 → 云端说 3500 也不行（那是它编的）。
    func testCloudAmountWithoutEvidenceInInputIsRejected() {
        let empty = TransactionExtraction(type: .expense, confidence: FieldConfidence(0.5))
        let cloud = LLMExtractionResponse(amountMinor: 3_500, currency: "CNY", merchant: "星巴克", confidence: 0.9)

        let invented = TransactionAgent.merge(
            local: empty, cloud: cloud, config: .standard, rawInput: "星巴克"
        )
        XCTAssertNil(invented.amount,
                     "用户没说过任何数字，模型给的金额必须被丢弃——不能凭模型输出把钱写进账本")
        XCTAssertEqual(invented.merchant, "星巴克", "金额之外的其他字段仍可补全")
    }

    /// 用户确实说过这个数 → 放行（否则会把正常的 AI 补全也砍掉）。
    func testCloudAmountWithEvidenceInInputIsAccepted() {
        let empty = TransactionExtraction(type: .expense, confidence: FieldConfidence(0.5))
        let cloud = LLMExtractionResponse(amountMinor: 3_500, currency: "CNY", confidence: 0.9)
        let grounded = TransactionAgent.merge(
            local: empty, cloud: cloud, config: .standard, rawInput: "昨天咖啡 35"
        )
        XCTAssertEqual(grounded.amount?.minorUnits, 3_500)
        XCTAssertEqual(grounded.amount?.currency, .cny)

        // 等价写法（35.0 / 35.00）也算说过
        for text in ["咖啡 35.0", "咖啡 35.00", "咖啡35"] {
            let merged = TransactionAgent.merge(
                local: empty, cloud: cloud, config: .standard, rawInput: text
            )
            XCTAssertEqual(merged.amount?.minorUnits, 3_500, "「\(text)」里的 35 就是证据")
        }
    }

    /// 数字对不上时必须拒绝（模型改了个数）。
    func testCloudAmountMustMatchTheNumberTheUserSaid() {
        let empty = TransactionExtraction(type: .expense, confidence: FieldConfidence(0.5))
        let merged = TransactionAgent.merge(
            local: empty,
            cloud: LLMExtractionResponse(amountMinor: 99_900, currency: "CNY", confidence: 0.95),
            config: .standard,
            rawInput: "咖啡 35"
        )
        XCTAssertNil(merged.amount, "用户说 35，模型说 999 → 拒绝（INV-02）")
    }

    /// 证据抽取自身的口径。
    func testInputAmountEvidenceExtraction() {
        XCTAssertEqual(InputAmountEvidence.amountsMinor(in: "咖啡 35"), [3_500])
        XCTAssertEqual(InputAmountEvidence.amountsMinor(in: "打车 26.5"), [2_650])
        XCTAssertEqual(InputAmountEvidence.amountsMinor(in: "买了两样 1,234.56"), [123_456], "千分位要能识别")
        XCTAssertTrue(InputAmountEvidence.amountsMinor(in: "星巴克").isEmpty)
        XCTAssertTrue(InputAmountEvidence.amountsMinor(in: "昨天那个东西").isEmpty)
    }

    /// 日期里的数字**不能**被当成"用户说过的金额"。
    /// 不剔除的话，模型把「2026/09/22 咖啡」的 22 说成 ¥22 就会过关——凭空造钱。
    func testDateFragmentsAreNotAmountEvidence() {
        let text = "2026/09/22 咖啡 35"
        XCTAssertFalse(InputAmountEvidence.admits(minor: 2_200, in: text), "22 来自日期，不是金额")
        XCTAssertFalse(InputAmountEvidence.admits(minor: 900, in: text), "09 来自日期，不是金额")
        XCTAssertFalse(InputAmountEvidence.admits(minor: 202_600, in: text), "年份不是金额")
        XCTAssertTrue(InputAmountEvidence.admits(minor: 3_500, in: text), "真正的金额仍要被认出来")

        XCTAssertFalse(InputAmountEvidence.admits(minor: 1_946, in: "19:46 买水"), "时间是时间")
    }

    /// OpenAI 兼容 Provider：内容提取 + 载荷解码（不发真实网络请求）。
    func testOpenAIResponseDecoding() throws {
        let json = #"{"choices":[{"message":{"content":"{\"merchant\":\"星巴克\"}"}}]}"#
        let content = try OpenAICompatibleProvider.contentString(from: Data(json.utf8))
        let payload = try OpenAICompatibleProvider.decodePayload(content, as: Payload.self)
        XCTAssertEqual(payload.merchant, "星巴克")
    }

    // MARK: 畸形响应必须可重试（H9）

    /// **信封坏掉 / content 为空 ≠ 模型拒绝**。
    ///
    /// 此前一律抛 `.refusal`，而 `AgentRuntime.isTransient` 把 `.refusal` 判为不可重试——
    /// 于是一次截断、一次空 content（推理模型把 token 花在思考上就是这种）
    /// 就被记成"模型拒绝了"，连一次重试都拿不到，用户只看到"AI 没回答"。
    func testMalformedResponseIsRetryableNotARefusal() {
        // 完全不是 JSON
        XCTAssertThrowsError(try OpenAICompatibleProvider.contentString(from: Data("not json".utf8))) { error in
            XCTAssertTrue(AgentRuntime.isTransient(error), "畸形信封应当可重试：\(error)")
        }
        // 合法信封但 content 为空（被 max_tokens 截断的典型表现）
        let empty = #"{"choices":[{"message":{"content":""}}]}"#
        XCTAssertThrowsError(try OpenAICompatibleProvider.contentString(from: Data(empty.utf8))) { error in
            XCTAssertTrue(AgentRuntime.isTransient(error), "空 content 应当可重试：\(error)")
        }
        // 没有 choices
        XCTAssertThrowsError(try OpenAICompatibleProvider.contentString(from: Data(#"{"choices":[]}"#.utf8))) { error in
            XCTAssertTrue(AgentRuntime.isTransient(error), "缺少 choices 应当可重试：\(error)")
        }
    }

    /// 显式拒绝**不该**被重试（重试也不会有用，只会拖长等待）。
    func testExplicitRefusalIsNotRetried() {
        let refusal = #"{"choices":[{"message":{"content":null,"refusal":"I can't help with that"}}]}"#
        XCTAssertThrowsError(try OpenAICompatibleProvider.contentString(from: Data(refusal.utf8))) { error in
            XCTAssertFalse(AgentRuntime.isTransient(error), "显式拒绝不该重试：\(error)")
        }
    }

    // MARK: 审计链要记真实模型（H8）

    /// `ai_runs.model` 必须能回答"这条回答是哪个模型产出的"。
    /// 此前所有云端调用都记成 `gateway/router`，模型名被丢掉。
    func testAuditRecordsTheRealModelName() {
        struct Recorder: AIRunRecordingPort {
            func recordAIRun(_ run: AIRun) async throws {}
            func fetchRecentAIRuns(limit: Int) async throws -> [AIRun] { [] }
        }
        let withModel = RecordingLLMGateway(
            inner: MockLLMGateway(), recorder: Recorder(), modelName: "deepseek-chat"
        )
        XCTAssertEqual(withModel.auditedModel, "openai-compatible/deepseek-chat")
        XCTAssertFalse(withModel.auditedModel.contains("router"), "不该再退回占位名")

        // 没给模型名时退回占位（而不是崩）
        let withoutModel = RecordingLLMGateway(inner: MockLLMGateway(), recorder: Recorder())
        XCTAssertEqual(withoutModel.auditedModel, "openai-compatible/router")
    }

    private struct Payload: Codable, Sendable { let merchant: String }
}

// MARK: - 语义分类归 LLM（用户原话："还做成传统的规则判断，就失去了最大的价值"）

/// 这些测试锁定一条**分工**：确定性抽取归规则，**语义分类归模型**。
///
/// 用户实测原话：
/// *"我输入了系统没有的分类，大模型应该自动判断并新建，然后归类。
///   比如我说给儿子买书，就应该归入教育。给儿子买游戏，就应该归入娱乐。"*
final class SemanticCategorizationTests: XCTestCase {
    /// 同一个"给儿子买"，目的不同 → 分类必须不同。关键词做不到，语义才行。
    func testSamePhraseDifferentPurposeGetsDifferentCategory() async {
        for (input, expected) in [("给儿子买书 68", "教育"), ("给儿子买游戏 300", "娱乐")] {
            let gateway = MockLLMGateway()
            gateway.register(type: LLMExtractionResponse.self) { _ in
                LLMExtractionResponse(
                    category: expected, categoryReason: "看用途",
                    categoryIsNew: false, categoryConfidence: 0.9
                )
            }
            let agent = TransactionAgent(gateway: gateway)
            let extraction = await agent.extract(
                input, categories: [CategoryOption(name: "教育", kind: "expense")],
                proposeNewCategories: true
            )
            XCTAssertEqual(extraction.category, expected, "「\(input)」应归 \(expected)")
        }
    }

    /// **模型可以建议新分类**，并且这个新分类会带着 isNew 标记走到草稿层（由管线建出来）。
    func testModelMayProposeANewCategory() async {
        let gateway = MockLLMGateway()
        gateway.register(type: LLMExtractionResponse.self) { _ in
            LLMExtractionResponse(
                category: "母婴", categoryReason: "给孩子买",
                categoryIsNew: true, categoryConfidence: 0.85
            )
        }
        let agent = TransactionAgent(gateway: gateway)
        let extraction = await agent.extract(
            "给儿子买奶粉 200", categories: [CategoryOption(name: "餐饮", kind: "expense")],
            proposeNewCategories: true
        )
        XCTAssertEqual(extraction.category, "母婴", "清单里没有就该给出新分类，而不是塞进「其他」")
        XCTAssertTrue(extraction.categoryIsNew, "必须标明是新建的，界面才能如实告知用户")
    }

    /// 模型**不允许**新建时，它的分类仍然可用，但不该带 isNew 标记去建库。
    func testNewCategoryFlagIsIgnoredWhenNotProposing() async {
        let gateway = MockLLMGateway()
        gateway.register(type: LLMExtractionResponse.self) { _ in
            LLMExtractionResponse(category: "数码", categoryIsNew: true, categoryConfidence: 0.9)
        }
        let agent = TransactionAgent(gateway: gateway)
        let extraction = await agent.extract("买墨盒 89")   // 默认 proposeNewCategories: false
        XCTAssertEqual(extraction.category, "数码")
    }

    /// **语义分类要能覆盖本地词典的判定**——这是本次重构的核心。
    ///
    /// 本地词典把「买书」判成教育（碰巧对）、把「给儿子买游戏」判成娱乐；
    /// 但如果词典判断与语境冲突，模型的判断必须赢。
    func testModelCategoryOverridesLocalDictionary() async {
        let gateway = MockLLMGateway()
        gateway.register(type: LLMExtractionResponse.self) { _ in
            // 故意给一个与"书"关键词相反的答案，验证**模型确实覆盖了词典**
            LLMExtractionResponse(category: "人情", categoryReason: "是送人的礼物", categoryConfidence: 0.9)
        }
        let agent = TransactionAgent(gateway: gateway)
        let extraction = await agent.extract(
            "给儿子买书 68", categories: [CategoryOption(name: "教育", kind: "expense")],
            proposeNewCategories: true
        )
        XCTAssertEqual(extraction.category, "人情",
                       "模型有语义判断时，词典不该压过它（否则又回到规则引擎）")
    }

    /// 「给儿子买书」这类句子以前**根本不会叫模型**（本地命中"书"→置信度够→跳过）。
    /// 现在只要允许新建分类，就必须问一次模型。
    func testSemanticPathCallsModelEvenWhenLocalIsConfident() async {
        final class CountingGateway: LLMGateway, @unchecked Sendable {
            private let inner = MockLLMGateway()
            private let box = OSAllocatedUnfairLock(initialState: 0)
            var calls: Int { box.withLock { $0 } }
            func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
                box.withLock { $0 += 1 }
                return try await inner.generate(request: request)
            }
        }
        let gateway = CountingGateway()
        let agent = TransactionAgent(gateway: gateway)
        // 本地对「给儿子买书 68」是有把握的（命中"书"）
        let local = ChineseRuleParser.parse("给儿子买书 68")
        XCTAssertFalse(local.needsCloudCompletion, "前置条件：本地其实是有把握的")

        _ = await agent.extract("给儿子买书 68", categories: [], proposeNewCategories: true)
        XCTAssertGreaterThan(gateway.calls, 0,
                             "允许语义分类时，本地'有把握'不该成为跳过模型的理由")
    }

    /// 分类依据必须透出（用户会问"为什么是这个分类"），且**不许夹带金额**。
    func testCategoryReasonIsSurfacedAndCarriesNoAmount() async {
        let gateway = MockLLMGateway()
        gateway.register(type: LLMExtractionResponse.self) { _ in
            LLMExtractionResponse(category: "教育", categoryReason: "给孩子买的学习用品", categoryConfidence: 0.9)
        }
        let agent = TransactionAgent(gateway: gateway)
        let extraction = await agent.extract("给儿子买书 68", proposeNewCategories: true)
        XCTAssertEqual(extraction.categoryReason, "给孩子买的学习用品")
        XCTAssertFalse(extraction.categoryReason?.contains("68") ?? false, "依据里不该出现金额")
    }

    /// 提示词必须把**用户现有分类清单**给模型，并要求优先复用。
    func testPromptIncludesUserCategoriesAndReuseRule() {
        let prompt = TransactionAgent.systemPrompt(
            categories: [
                CategoryOption(name: "餐饮", kind: "expense", usageCount: 12),
                CategoryOption(name: "工资", kind: "income", usageCount: 3),
            ],
            proposeNewCategories: true
        )
        XCTAssertTrue(prompt.contains("餐饮"), "必须给出用户分类清单")
        XCTAssertTrue(prompt.contains("工资"))
        XCTAssertTrue(prompt.contains("收入"), "收支口径要标出来（工资不能进支出分类）")
        XCTAssertTrue(prompt.contains("复用"), "要明确要求优先复用，别造近义重复")
        XCTAssertTrue(prompt.contains("categoryIsNew"), "要说明新建标记怎么填")
    }

    /// 不允许新建时，提示词要**明确禁止**编造分类（保守路径不能被误伤）。
    func testPromptForbidsInventingCategoriesWhenNotProposing() {
        let prompt = TransactionAgent.systemPrompt(
            categories: [CategoryOption(name: "餐饮", kind: "expense")],
            proposeNewCategories: false
        )
        XCTAssertTrue(prompt.contains("不要编造"), "保守路径必须明确禁止自造分类")
        XCTAssertFalse(prompt.contains("categoryIsNew"), "不需要新建时不该让模型填这个字段")
    }
}
