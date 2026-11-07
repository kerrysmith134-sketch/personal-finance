import XCTest
import os
@testable import YuzhangAI

/// Agentic 问答路径接入占位符回答：把 explain-v2 的契约扩展到
/// `LLMAgentPlanner.composeAnswer`。
///
/// 根因：旧 composeAnswer 把工具输出 JSON 塞进 prompt、模型**手写** headline
/// （含自己换算的数字），只靠 `NumericFirewall.allowedNumbers`（允许集=工具输出里的数字）
/// 事后拦截。漏的是同一类**归属错**：模型可以引用工具输出里真实存在但属于另一个字段的
/// 数字（把餐饮的 300 说成交通的），集合级校验拦不住——数字过了模型的手，
/// 「数字对、归属错」就无法机器保证。
///
/// 契约（与 `PlaceholderAnswerTests` / `ExplanationWiringTests` 钉住的 explain-v2 相同）：
/// 模型只输出模板与 `{{nN}}` 槽位引用，数值由 App 从确定性槽位表替换；
/// 模板里 `{{...}}` 之外出现任何裸数字 → 整条拒绝。
final class AgentPlaceholderAnswerTests: XCTestCase {
    private func results(_ outputs: [(tool: String, output: String)]) -> [ToolResult] {
        outputs.map { ToolResult(call: ToolCall(tool: $0.tool), output: $0.output, isError: false) }
    }

    /// 在槽位表里按 path 找 id（path 是标注的公开契约，测试按 path 断言而不是数 n0/n1…，
    /// 但编号顺序本身另有一条钉子测试）。
    private func id(_ path: String, in annotated: AnnotatedAnswer) -> String {
        guard let slot = annotated.slots.values.first(where: { $0.path == path }) else {
            XCTFail("槽位表里没有 \(path)：\(annotated.slots)")
            return ""
        }
        return slot.id
    }

    // MARK: - 1. 标注

    /// 数值叶子带标记（原地、跟在值后面）、含数字的字符串带标记、
    /// 不含数字的字符串 / bool / null 无标记（模型可直引，规则对模型更简单：
    /// 「凡是有数字的值后面都有 {{nN}} 标记」）。
    func testAnnotationMarksOnlyLeavesThatContainDigits() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow",
             output: #"{"available":true,"breach_date":null,"month_expense_minor":1500000,"month_note":"餐饮"}"#),
            (tool: "get_cash_timeline", output: #"{"minimum_date":"10月20日"}"#),
        ]))
        let text = annotated.transcript
        // 数值叶子：标记紧跟值，键名紧邻值即上下文（token 开销最小）
        XCTAssertTrue(text.contains(#""month_expense_minor":1500000{{n0}}"#), text)
        // 含数字的字符串叶子同样带标记（跨工具输出顺序编号 → 第二个被标记的叶子是 n1）
        XCTAssertTrue(text.contains(#""minimum_date":"10月20日"{{n1}}"#), text)
        // 不含数字的字符串：无标记，模型可直引
        XCTAssertTrue(text.contains(#""month_note":"餐饮""#), text)
        XCTAssertFalse(text.contains(#"餐饮"{{"#), "不含数字的值不加标记：\(text)")
        // bool / null：无标记
        XCTAssertFalse(text.contains("true{{"), text)
        XCTAssertFalse(text.contains("null{{"), text)
        // 槽位表记录 (id, path, rawValue)
        XCTAssertEqual(annotated.slots["n0"]?.path, "get_cashflow.month_expense_minor")
        XCTAssertEqual(annotated.slots["n1"]?.path, "get_cash_timeline.minimum_date")
        XCTAssertEqual(annotated.slots["n1"]?.rawValue, .text("10月20日"))
        XCTAssertEqual(annotated.slots["n0"]?.rawValue, .number(raw: "1500000", integer: 1_500_000))
    }

    /// 数组叶子的 path 用下标；键序按 sortedKeys 排（编号因此可复现）。
    func testAnnotationPathsUseArrayIndices() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_spending",
             output: #"{"categories":[{"name":"餐饮","minor":30000,"change_percent":12}]}"#),
        ]))
        // 对象内键序排序：change_percent < minor < name → 编号按此顺序
        XCTAssertEqual(id("get_spending.categories[0].change_percent", in: annotated), "n0")
        XCTAssertEqual(id("get_spending.categories[0].minor", in: annotated), "n1")
        let text = annotated.transcript
        XCTAssertTrue(text.contains(#""minor":30000{{n1}}"#), text)
        XCTAssertFalse(text.contains(#"餐饮"{{"#), "无数字的分类名不加标记：\(text)")
    }

    /// 标注确定性：同输入两次逐字一致；同一份数据换键序进来也逐字一致
    /// （JSONSerialization 解析回来是 Dictionary，遍历顺序不进契约——显式排序钉死）。
    func testAnnotationIsDeterministic() {
        let a = AnswerSlotAnnotator.annotate(results([("get_cashflow", #"{"b":2,"a":1}"#)]))
        let b = AnswerSlotAnnotator.annotate(results([("get_cashflow", #"{"b":2,"a":1}"#)]))
        XCTAssertEqual(a.transcript, b.transcript)
        XCTAssertEqual(a.slots, b.slots)
        // 同一逻辑 JSON、不同键序 → 结果必须逐字相同（编号不会因 hash seed 漂移）
        let shuffled = AnswerSlotAnnotator.annotate(results([("get_cashflow", #"{"a":1,"b":2}"#)]))
        XCTAssertEqual(a.transcript, shuffled.transcript)
        XCTAssertEqual(a.slots, shuffled.slots)
    }

    /// 解析失败的块与出错块：原样发送、跳过标注（Fail Closed——
    /// 没有标记 = 该块里的数字模型一个都引用不了，它只能写裸数字，而裸数字被禁）。
    func testUnparseableAndErrorBlocksAreSentVerbatimWithoutMarkers() {
        let annotated = AnswerSlotAnnotator.annotate([
            ToolResult(call: ToolCall(tool: "broken"), output: "{不是 JSON 123", isError: false),
            ToolResult(call: ToolCall(tool: "get_cashflow"), output: #"{"error":"x"}"#, isError: true),
        ])
        let text = annotated.transcript
        XCTAssertTrue(text.contains("{不是 JSON 123"), text)
        XCTAssertTrue(text.contains("（出错）"), text)
        XCTAssertFalse(text.contains("{{n"), "跳过标注的块里不该有任何槽位标记：\(text)")
        XCTAssertTrue(annotated.slots.isEmpty)
    }

    // MARK: - 3. 渲染值

    /// `_minor` 键 → ¥ 金额（含负数，符号在 ¥ 前，走 MoneyText 唯一实现）；
    /// 非金额数值（percent/count）原样渲染。
    func testMinorKeysRenderAsMoneyAndOtherNumbersStayVerbatim() throws {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow",
             output: #"{"change_percent":12.5,"count":3,"income_minor":1500000,"spent_minor":-5000}"#),
        ]))
        let template = ExplanationResponse(
            headline: "{{\(id("get_cashflow.change_percent", in: annotated))}} "
                + "{{\(id("get_cashflow.count", in: annotated))}} "
                + "{{\(id("get_cashflow.income_minor", in: annotated))}} "
                + "{{\(id("get_cashflow.spent_minor", in: annotated))}}",
            detail: ""
        )
        let rendered = try AnswerSlotRenderer.render(template, slots: annotated.slots)
        XCTAssertEqual(rendered.headline, "12.5 3 ¥15,000 -¥50")
    }

    // MARK: - 4/5/6. 模板渲染与拒绝

    /// 合法模板 → 槽位被确定性替换、无残留 `{{`。
    func testValidTemplateGetsSubstitutedDeterministically() throws {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_expense_minor":80000,"month_net_minor":1420000}"#),
        ]))
        let template = ExplanationResponse(
            headline: "本月支出 {{\(id("get_cashflow.month_expense_minor", in: annotated))}}，"
                + "结余 {{\(id("get_cashflow.month_net_minor", in: annotated))}}",
            detail: ""
        )
        let rendered = try AnswerSlotRenderer.render(template, slots: annotated.slots)
        XCTAssertEqual(rendered.headline, "本月支出 ¥800，结余 ¥14,200")
        XCTAssertFalse(rendered.headline.contains("{{"), "槽位必须全部替换：\(rendered.headline)")
    }

    /// 模板含裸数字 → 抛错（旧式带数字回答整条拒绝，契约同 explain-v2）。
    func testRawDigitInTemplateIsRejected() {
        let annotated = AnswerSlotAnnotator.annotate(results([
            (tool: "get_cashflow", output: #"{"month_expense_minor":80000}"#),
        ]))
        let oldStyle = ExplanationResponse(headline: "本月支出 800 元", detail: "")
        XCTAssertThrowsError(try AnswerSlotRenderer.render(oldStyle, slots: annotated.slots)) { error in
            XCTAssertEqual(error as? AnswerSlotError, .rawDigitInTemplate)
        }
    }

    /// 未知槽位 / 未闭合 `{{` → 抛错（宁可退回确定性回答，不留一个没替换的 {{）。
    func testUnknownAndUnclosedSlotsAreRejected() {
        let slots = [String: AgentAnswerSlot]()
        // 未闭合且无裸数字的 `{{`：裸数字扫描放行，由替换阶段兜住。
        // （截断产生的 `{{n5` 带数字 → 更早的裸数字扫描就拦下，两种都整条拒绝。）
        // 前缀刻意用「见」：Character.isNumber 对「参/一/十」这类带数值的汉字也返回
        // true（Unicode Numeric_Type），用「参考」当模板前缀会被裸数字扫描先拦下。
        XCTAssertThrowsError(
            try AnswerSlotRenderer.render(ExplanationResponse(headline: "见 {{abc", detail: ""), slots: slots)
        ) { error in
            XCTAssertEqual(error as? AnswerSlotError, .unclosedSlot("{{abc"))
        }
        // 未知槽位：纯槽位模板，前缀问题同上（这里只要求走到替换阶段）。
        XCTAssertThrowsError(
            try AnswerSlotRenderer.render(ExplanationResponse(headline: "{{n9}}", detail: ""), slots: slots)
        ) { error in
            XCTAssertEqual(error as? AnswerSlotError, .unknownSlot("n9"))
        }
    }

    // MARK: - 7. 错误描述必须是中文

    /// AgentLoop 的 fallbackReason 是 `"作答失败：\(error)"` 直接拼接：
    /// enum 默认描述会把英文枚举名漏给用户（项目既有教训「不许把枚举名漏给用户」）。
    func testErrorDescriptionsAreChinese() {
        let errors: [AnswerSlotError] = [
            .rawDigitInTemplate, .unknownSlot("n9"), .unclosedSlot("{{n0"),
        ]
        for error in errors {
            let text = String(describing: error)
            XCTAssertFalse(text.contains("rawDigitInTemplate"), text)
            XCTAssertFalse(text.contains("unknownSlot"), text)
            XCTAssertFalse(text.contains("unclosedSlot"), text)
            XCTAssertFalse(text.contains("AnswerSlotError"), text)
            XCTAssertTrue(text.contains(where: { $0.isCJK || $0 == " " }), "应是中文描述：\(text)")
        }
    }

    // MARK: - 8/9. 端到端：composeAnswer + MockLLMGateway

    /// 合法槽位模板 → 返回文本含格式化金额、无 `{{`、且过数字防火墙（双保险）。
    func testComposeAnswerRendersSlotTemplateEndToEnd() async throws {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(headline: "本月支出 {{n0}}，结余 {{n1}}", detail: "")
        }
        let planner = LLMAgentPlanner(gateway: gateway)
        let toolResults = results([
            (tool: "get_cashflow", output: #"{"month_expense_minor":80000,"month_net_minor":1420000}"#),
        ])
        let answer = try await planner.composeAnswer(question: "这个月花得怎么样？", toolResults: toolResults)
        XCTAssertEqual(answer, "本月支出 ¥800，结余 ¥14,200")
        XCTAssertFalse(answer.contains("{{"), "槽位必须全部替换：\(answer)")
        // 渲染值全部源自工具输出 → 必然通过防火墙（AgentLoop/AgentRuntime 的双保险）
        let allowed = NumericFirewall.allowedNumbers(toolOutputs: toolResults.map(\.output))
        XCTAssertFalse(NumericFirewall.introducesNewNumbers(answer, allowed: allowed), answer)
    }

    /// 旧式回答（模型直接写数字）在端到端路径被拒 → composeAnswer throw →
    /// 上层走既有 fallback（INV-18）。
    func testComposeAnswerRejectsOldStyleDigitAnswer() async {
        let gateway = MockLLMGateway()
        gateway.register(type: ExplanationResponse.self) { _ in
            ExplanationResponse(headline: "本月支出 800 元", detail: "")
        }
        let planner = LLMAgentPlanner(gateway: gateway)
        do {
            _ = try await planner.composeAnswer(
                question: "这个月花得怎么样？",
                toolResults: results([(tool: "get_cashflow", output: #"{"month_expense_minor":80000}"#)])
            )
            XCTFail("旧式带数字回答必须整条拒绝")
        } catch {
            XCTAssertEqual(error as? AnswerSlotError, .rawDigitInTemplate)
        }
    }

    /// prompt/schema 版本一并升到 agent-answer-v2 / agent-answer-2
    /// （此前 grep 确认没有测试钉死旧值——这里把新值钉住，防止悄悄回退）。
    func testAnswerPromptVersionIsAgentAnswerV2() async throws {
        let gateway = CapturingAnswerGateway(
            response: ExplanationResponse(headline: "{{n0}}", detail: "")
        )
        let planner = LLMAgentPlanner(gateway: gateway)
        _ = try await planner.composeAnswer(
            question: "?",
            toolResults: results([(tool: "get_cashflow", output: #"{"month_expense_minor":80000}"#)])
        )
        XCTAssertEqual(gateway.recorded.promptVersion, "agent-answer-v2")
        XCTAssertEqual(gateway.recorded.schemaVersion, "agent-answer-2")
        // 核心规则必须在系统提示里（改提示词把「禁止数字」弄丢了这条先红）
        XCTAssertTrue(gateway.recorded.systemPrompt.contains("禁止出现任何数字字符"),
                      gateway.recorded.systemPrompt)
    }

    // MARK: - 10. trim 加固

    /// 超预算截断可能把 `{{n5}}` 从中间切断：残留的未闭合 `{{` 会让模型以为标记还在，
    /// 也会让渲染器按未闭合槽位整条拒绝。回退到该 `{{` 之前。
    func testTrimNeverLeavesAnUnclosedSlotMarker() {
        let budget = AgentContextBudget.transcriptCharacterBudget(contextTokens: 4_096)
        // 前缀刚好在 `{{n5` 中间截断
        let cutInside = String(repeating: "x", count: budget - 2) + "{{n5}}尾部还有字"
        let trimmed = AgentContextBudget.trimTranscript(cutInside, contextTokens: 4_096)
        XCTAssertFalse(trimmed.contains("{{"),
                       "裁剪后不得残留未闭合 {{：\(trimmed.suffix(40))")
        XCTAssertTrue(trimmed.contains("截断"), "截断必须显式告知模型")
        // 完整落在截断点之前的标记必须保留（模型还要引用它）
        let keepWhole = "{{n0}}是答案" + String(repeating: "y", count: budget)
        let trimmedWhole = AgentContextBudget.trimTranscript(keepWhole, contextTokens: 4_096)
        XCTAssertTrue(trimmedWhole.contains("{{n0}}"), String(trimmedWhole.prefix(40)))
    }

    // MARK: - 辅助

    /// 记录「实际发出去的请求」的网关：断言 prompt/schema 版本与系统提示内容，
    /// 同时按固定模板应答（结构经 JSON 往返解码成调用方的 T，与真实网关同路径）。
    private final class CapturingAnswerGateway: LLMGateway, @unchecked Sendable {
        // 用作用域锁而不是 NSLock：NSLock 的 lock/unlock 在 async 上下文里不可用。
        private let state = OSAllocatedUnfairLock(
            initialState: (promptVersion: "", schemaVersion: "", systemPrompt: "")
        )
        private let response: ExplanationResponse

        init(response: ExplanationResponse) { self.response = response }

        func generate<T: Decodable & Sendable>(request: StructuredLLMRequest<T>) async throws -> T {
            state.withLock {
                $0 = (request.promptVersion, request.schemaVersion, request.systemPrompt)
            }
            let data = try JSONEncoder().encode(response)
            return try JSONDecoder().decode(T.self, from: data)
        }

        var recorded: (promptVersion: String, schemaVersion: String, systemPrompt: String) {
            state.withLock { $0 }
        }
    }
}

private extension Character {
    /// 中文字符（断言错误描述不漏英文枚举名时用）。
    var isCJK: Bool { isASCII == false && isLetter }
}
