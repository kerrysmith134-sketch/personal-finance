import Foundation
import YuzhangShared

// Agentic 问答路径的占位符回答：把 explain-v2 的契约扩展到
// `LLMAgentPlanner.composeAnswer`（本文件 = 标注 + 渲染的全部实现）。
//
// 根因：旧 composeAnswer 把工具输出 JSON 塞进 prompt，模型**手写** headline
// （含自己换算的数字），只靠 `NumericFirewall.allowedNumbers`（允许集=工具输出里的数字）
// 事后拦截。漏的是同一类**归属错**：模型可以引用工具输出里真实存在但属于另一个字段的
// 数字——把餐饮的 300 说成交通的，集合级校验照样放行，因为"300 确实在工具输出里"。
//
// 根治办法与 explain-v2 相同：**数字物理上不过模型的手**。
//   1) 标注（annotate）：工具输出里每个带数字的值后面跟一个 {{nN}} 槽位标记，
//      并记录 (id, path, rawValue) 槽位表；
//   2) 模型只输出模板与槽位引用，回答里禁止出现任何裸数字；
//   3) 渲染（render）：先扫裸数字（拒绝），再把 {{nN}} 替换成确定性渲染值。
// 归属错因此在物理上不再可能：模型能写的只有"引用哪个槽位"，而槽位与值是一起标注的。

// MARK: - 模板扫描器（与 ExplanationAgent 共用同一口径）

/// `{{...}}` 之外是否还有裸数字。
///
/// **为什么抽成共享**：项目有明确教训（SafeNumber）——同一口径两份实现会悄悄跑偏。
/// explain-v2（ExplanationAgent）与 agent-answer-v2（本文件的渲染器）拒绝裸数字的
/// 判定必须逐字节一致，否则会出现"解释层放行、Agent 层拒绝"（或反过来）的分裂口径。
enum PlaceholderScanner {
    /// 逐字符扫描：`{{...}}` 之外出现任何数字 → true（拒绝）。
    ///
    /// 语义与 explain-v2 的 `hasDigitOutsideSlots` 完全一致（原实现搬到这里，
    /// `ExplanationAgent.render` 改为调用本函数）：
    /// 未闭合的 `{{` 按裸文本处理（里面的数字算裸数字）。
    ///
    /// 口径（2026-11-10 三渲染器统一修正）：**数值汉字不算数字**。
    ///
    /// 原实现直接用 `Character.isNumber`——它对「一 / 十 / 百」这类带数值的汉字
    /// （Unicode Numeric_Type）也返回 true，于是「第一」「一周」「后一笔」整条被拒。
    /// 对 explain 的 detail 尚可忍受，但对洞察/提议卡（detail 是主内容）意味着
    /// 模型几乎必然踩雷 → 频繁退回确定性文案，用户体感"AI 时灵时不灵"。
    ///
    /// 为什么放开是安全的：数字走私的最后一道闸是 `NumericFirewall`，它的
    /// `\\d+` 正则**从来只认 ASCII 数字**——汉字数值本来就不在拦截范围，
    /// 把它们当"数字"只是让模板写作变得不可能，没有增加任何安全边际。
    /// 真正要拦的：ASCII 数字与全角数字（`０-９`），用显式集合判定。
    static func hasDigitOutsideSlots(_ text: String) -> Bool {
        let digitCharacters: Set<Character> = [
            "0", "1", "2", "3", "4", "5", "6", "7", "8", "9",
            "０", "１", "２", "３", "４", "５", "６", "７", "８", "９",
        ]
        var remaining = Substring(text)
        while let start = remaining.range(of: "{{") {
            guard let end = remaining.range(of: "}}", range: start.upperBound..<remaining.endIndex) else {
                // 未闭合的槽位按裸文本处理（里面的数字算裸数字）。
                return remaining[start.lowerBound...].contains(where: digitCharacters.contains)
            }
            remaining = remaining[..<start.lowerBound] + "\u{0}" + remaining[end.upperBound...]
        }
        return remaining.contains(where: digitCharacters.contains)
    }
}

// MARK: - 槽位

/// 槽位记录的叶子原值。
///
/// 为什么数值要带两份表示：`raw` 是工具输出里的原始字面（渲染超范围时原样回退，
/// 绝不 trap——SafeNumber 教训：模型/工具给的数可能大到 Int64 装不下）；
/// `integer` 仅在能**精确**表示为 Int64 时有值（金额渲染要走 Int64 的 MoneyText）。
public enum AgentSlotValue: Sendable, Equatable {
    case number(raw: String, integer: Int64?)
    case text(String)
}

/// 一个被标注的值：`(id, path, rawValue)`。
/// `path` 形如 `get_cashflow.month_income_minor`、`get_spending.categories[0].minor`
/// （工具名 + JSON 路径，数组用下标）——供错误信息与测试断言用。
public struct AgentAnswerSlot: Sendable, Equatable {
    public let id: String
    public let path: String
    public let rawValue: AgentSlotValue
}

/// 标注结果：带标记的 transcript + 槽位表（id → 槽位）。
public struct AnnotatedAnswer: Sendable, Equatable {
    public let transcript: String
    public let slots: [String: AgentAnswerSlot]
}

// MARK: - 标注（annotate）

public enum AnswerSlotAnnotator {
    /// 按 composeAnswer 既有的 transcript 构建顺序（`[工具名] 输出`，逐行拼接）
    /// 生成带槽位标记的 transcript。
    public static func annotate(_ results: [ToolResult]) -> AnnotatedAnswer {
        var slots: [String: AgentAnswerSlot] = [:]
        var counter = 0
        var lines: [String] = []
        for result in results {
            let head = "[\(result.call.tool)] \(result.isError ? "（出错）" : "")"
            // Fail Closed：出错块、解析失败的块**跳过标注**，原样发送——
            // 没有标记 = 模型引用不了其中任何数字（它只能写裸数字，而裸数字被禁）。
            // 为什么不让坏块也硬标注：JSON 都解析不了就没有可靠的叶子与路径，
            // 硬标注反而会造出一个"路径对不上值"的假槽位表。
            guard !result.isError,
                  let data = result.output.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data) else {
                lines.append(head + result.output)
                continue
            }
            lines.append(head + render(parsed, path: result.call.tool, slots: &slots, counter: &counter))
        }
        return AnnotatedAnswer(transcript: lines.joined(separator: "\n"), slots: slots)
    }

    /// 把解析后的 JSON 重建为**带标记**的紧凑文本。
    ///
    /// 为什么不"在原字符串里原地插标记"：JSONSerialization 不提供叶子的字符位置，
    /// 手写定位器漏一个转义就是坏 JSON。重建的代价是键序变为排序序、格式变紧凑——
    /// transcript 只给模型看，数字逐个来自原始叶子，防火墙口径不受影响。
    private static func render(
        _ value: Any,
        path: String,
        slots: inout [String: AgentAnswerSlot],
        counter: inout Int
    ) -> String {
        switch value {
        case let dict as [String: Any]:
            // **键序显式排序**（= JSONSerialization `.sortedKeys` 的语义）：
            // 解析回来是 Dictionary，遍历顺序不保证（hash seed 每进程不同）。
            // 槽位编号必须与模型看到的顺序一致且可复现，否则同一个问题两次
            // 标注出的 n0 指向不同的值——渲染就会张冠李戴（这正是归属错本身）。
            var items: [String] = []
            for key in dict.keys.sorted() {
                let childPath = path.isEmpty ? key : path + "." + key
                guard let child = dict[key] else { continue }
                items.append(jsonString(key) + ":" + render(child, path: childPath, slots: &slots, counter: &counter))
            }
            return "{" + items.joined(separator: ",") + "}"
        case let array as [Any]:
            var items: [String] = []
            for (index, element) in array.enumerated() {
                items.append(render(element, path: path + "[\(index)]", slots: &slots, counter: &counter))
            }
            return "[" + items.joined(separator: ",") + "]"
        case let number as NSNumber:
            // bool 必须先于数值挡掉：JSON 的 true/false 在 Foundation 里就是 NSNumber，
            // 不挡会被当数字标注（模型可直写的值不该有标记，规则要对模型简单）。
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            // 数值叶子：**全部**带标记（percent/count/金额一视同仁——
            // 规则对模型就一句话：凡是有数字的值后面都有 {{nN}} 标记）。
            let raw = number.stringValue
            let id = "n\(counter)"
            counter += 1
            slots[id] = AgentAnswerSlot(id: id, path: path, rawValue: .number(raw: raw, integer: exactInt64(number)))
            return raw + "{{\(id)}}"
        case let text as String:
            // 字符串叶子：只有**含数字**的才标注（"餐饮"这种不标，模型可直引）。
            guard text.contains(where: \.isNumber) else { return jsonString(text) }
            let id = "n\(counter)"
            counter += 1
            slots[id] = AgentAnswerSlot(id: id, path: path, rawValue: .text(text))
            return jsonString(text) + "{{\(id)}}"
        case is NSNull:
            return "null"
        default:
            // 理论上到不了（JSONSerialization 只产出上面几类）；兜底当无标记文本发出去，
            // 宁可少一个槽位，也不在 transcript 里留半截类型错误。
            return jsonString(String(describing: value))
        }
    }

    /// NSNumber → 可精确表示的 Int64；超范围返回 nil（渲染时原样回退）。
    ///
    /// 守卫口径与 `SafeNumber` 一致：超过 2^53 后 Double 不再能精确表示整数，
    /// 强转 Int64 会**悄悄丢位**——金额少一分都是错账，宁可原样字符串。
    private static func exactInt64(_ number: NSNumber) -> Int64? {
        let double = number.doubleValue
        guard double.isFinite, double == double.rounded(),
              double >= -9_007_199_254_740_992, double <= 9_007_199_254_740_992 else {
            return nil
        }
        return Int64(double)
    }

    /// 叶子字符串 → 合法 JSON 字面（带引号）。走 JSONSerialization 而不是手写转义：
    /// 手写漏掉一个控制字符/反斜杠就是坏 JSON，模型看到破碎的 transcript 会开始瞎猜。
    private static func jsonString(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed]) else {
            // 理论上到不了；退化成最小转义，至少不让引号逃出字符串边界。
            return "\"" + text.replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - 渲染错误（必须中文）

/// 渲染失败的三种形态。
///
/// **为什么必须带中文 `CustomStringConvertible`**：AgentLoop / AgentRuntime 的
/// fallbackReason 是 `"作答失败：\(error)"` 直接拼接——enum 默认描述会把英文枚举名
/// （rawDigitInTemplate…）原样漏给用户。项目已有「不许把枚举名漏给用户」的教训。
public enum AnswerSlotError: Error, Equatable, CustomStringConvertible {
    /// 模板里出现了槽位之外的裸数字（旧式回答——正是"归属错"的载体）。
    case rawDigitInTemplate
    /// 引用了槽位表里不存在的槽位（自创编号，或引用了被裁掉的编号）。
    case unknownSlot(String)
    /// `{{` 没有闭合（模型写残、或上下文截断切出来的残标记）。
    case unclosedSlot(String)
    /// 数值的身份被说反（P2-1：收入写成支出之类）——集合级防火墙拦不住，语义检查拦。
    case semanticMisattribution(claimedAs: String, expected: String, context: String)

    public var description: String {
        switch self {
        case .rawDigitInTemplate:
            return "回答里出现了槽位之外的数字（旧式带数字回答已整条拒绝）"
        case .unknownSlot(let token):
            return "引用了不存在的槽位 {{\(token)}}"
        case .unclosedSlot(let tail):
            return "槽位标记没有闭合：\(tail)"
        case .semanticMisattribution(let claimedAs, let expected, _):
            return "数字的归属对不上（说法里是「\(claimedAs)」，证据是「\(expected)」），已整条拒绝"
        }
    }
}

// MARK: - 模板渲染（substitute + 校验）

public enum AnswerSlotRenderer {
    /// 把模型给的**模板**渲染成最终文案。
    ///
    /// 渲染顺序与 `ExplanationAgent.render` 一致：**先扫裸数字（拒绝），再替换**。
    /// 为什么必须先扫：替换后的文本里槽位值本身含数字，再扫就分不清
    /// "模型自己写的"和"我们插进去的"，旧式带数字回答会漏网。
    public static func render(
        _ template: ExplanationResponse,
        slots: [String: AgentAnswerSlot]
    ) throws -> ExplanationResponse {
        for text in [template.headline, template.detail] {
            if PlaceholderScanner.hasDigitOutsideSlots(text) { throw AnswerSlotError.rawDigitInTemplate }
        }
        return ExplanationResponse(
            headline: try substitute(template.headline, slots: slots),
            detail: try substitute(template.detail, slots: slots)
        )
    }

    private static func substitute(_ template: String, slots: [String: AgentAnswerSlot]) throws -> String {
        var result = ""
        var rest = Substring(template)
        while let start = rest.range(of: "{{") {
            result += rest[..<start.lowerBound]
            let afterStart = rest[start.upperBound...]
            guard let end = afterStart.range(of: "}}") else {
                // 未闭合：整条拒绝（宁可退回确定性回答，也不留半截 {{ 给用户看）。
                throw AnswerSlotError.unclosedSlot(String(rest[start.lowerBound...]))
            }
            let token = String(afterStart[..<end.lowerBound])
            rest = afterStart[end.upperBound...]
            // 槽位必须真实存在：token 不是 n 编号、或编号不在表里（自创/越界/被裁掉）→ 拒绝。
            guard token.hasPrefix("n"), let slot = slots[token] else {
                throw AnswerSlotError.unknownSlot(token)
            }
            result += renderValue(slot)
        }
        result += rest
        return result
    }

    /// 槽位 → 确定性渲染值（数值口径的唯一实现，见文件头）。
    static func renderValue(_ slot: AgentAnswerSlot) -> String {
        switch slot.rawValue {
        case .text(let text):
            return text
        case .number(let raw, let integer):
            // path 最后一段是 `minor` / `*_minor` → 金额：走 `MoneyText.format(minor:)`
            // （YuzhangShared 唯一实现：¥、负号在前、千分位、Int64.min 不崩——
            //  这里自己拼字符串就是再养一个口径，SafeNumber 的教训不犯第二遍）。
            if isMinorKey(slot.path) {
                if let integer { return MoneyText.format(minor: integer) }
                // 超出 Int64 精确表示范围：原样回退，绝不 trap（拒绝而非崩溃）。
                return raw
            }
            // 其他数值：整数直接给整数字符串。
            if let integer { return String(integer) }
            // double 描述去尾 .0。工具输出的 percent/count 都是 %.0f/%.1f 格式化的，
            // 正常不会出现浮点尾巴；这里只是防御（stringValue 对 integral double
            // 本就给 "12"，走到这一步的是真小数）。
            return raw.hasSuffix(".0") ? String(raw.dropLast(2)) : raw
        }
    }

    /// path 最后一段是否是金额键（`minor` 或以 `_minor` 结尾）。
    private static func isMinorKey(_ path: String) -> Bool {
        guard let last = path.split(separator: ".").last else { return false }
        return last == "minor" || last.hasSuffix("_minor")
    }
}
