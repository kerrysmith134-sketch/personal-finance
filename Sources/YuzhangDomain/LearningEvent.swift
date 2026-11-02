import Foundation

// 自学习 / 自进化（本系统的核心特征）。
//
// ## 一句话架构
//
//     LLM 是**传感器**：它读到的不是"真值"，是**观察**。
//     观察 → 事件流 → 洞见 → 提案 → 过闸门 → 应用 → **回测**（回到观察）
//
// 这条环里最容易自欺的地方是**最后一步**：如果不回测，
// "系统在进化"就只是一句信念——学错了没人知道，学对了也没证据。
// 所以每个提案都带 `expectedEffect`，应用后必须有**改进被观察到**才算成立。
//
// ## 三条不变量（写入代码，不只写在文档）
//
// 1. **传感器不产出真值**：LLM 的观察只是 `LearningEvent`，永远不直接改账本（INV-02/15）。
// 2. **只有行为改变才叫学习**：一条洞见如果既不改变任何行为、也不改变任何排序/路由，
//    那它不是学习，只是统计。所以 `Insight.proposal` 必须可执行。
// 3. **可撤销是准入条件**：任何不可撤销的提案（例如删数据）一律不接受为"学习"。

// MARK: - 观察（事件流）

/// 一次**学习观察**：谁改了什么，从什么改成什么。
///
/// 为什么把"AI 预测"和"用户结果"放在**同一条事件**里：
/// 二者的**差值**才是监督信号。分开存（预测一处、结果一处）就需要事后配对，
/// 配对逻辑一旦有偏差，学到的规律就是错的——而错得很隐蔽。
public struct LearningEvent: Hashable, Codable, Sendable, Identifiable {
    public let id: UUID
    public let occurredAt: Date
    /// 涉及的对象（一笔交易、一个商户、一个分类…）。
    public let subject: Subject
    /// 这次观察的字段级变化。**空数组不代表没发生**（例如"用户接受了 AI 的建议"）。
    public let changes: [FieldChange]
    /// 这条记录是账本事实，还是 AI 的观察？（账本事实优先级永远更高）
    public let provenance: Provenance
    /// 用户当时是**怎么输入的**（语音/打字/拍照…）。
    ///
    /// 单独记在事件上而不是只从 `Transaction.source` 读：学习要回答的是
    /// "**哪种输入方式容易出错**"，而这需要与"当时 AI 猜了什么"绑在一起看。
    public let modality: Modality

    public init(
        id: UUID = UUID(),
        occurredAt: Date,
        subject: Subject,
        changes: [FieldChange],
        provenance: Provenance,
        modality: Modality
    ) {
        self.id = id
        self.occurredAt = occurredAt
        self.subject = subject
        self.changes = changes
        self.provenance = provenance
        self.modality = modality
    }

    /// 用户是否**否定了 AI 的判断**（= 出现了"AI 猜的"被改掉的字段）。
    public var isCorrection: Bool {
        changes.contains { $0.origin == .aiPrediction && $0.before != $0.after }
    }

    /// 涉及哪些字段（用于按字段聚合）。
    public var correctedFields: [String] {
        changes.filter { $0.origin == .aiPrediction && $0.before != $0.after }.map(\.field)
    }

    public enum Subject: Hashable, Codable, Sendable {
        case transaction(UUID)
        case merchant(String)
        case category(String)
        /// 与具体对象无关的观察（例如"这次整句都没听懂"）。
        case utterance
    }

    public enum Provenance: String, Codable, Sendable {
        /// 账本事实（用户确认后的结果）。
        case ledger
        /// AI 的观察/猜测（未确认前）。
        case observation
    }

    /// 用户的输入方式。与 `TransactionSource` 对应，但**刻意独立**：
    /// 学习关心的维度可能比"记账来源"更细（例如同样是打字，"确认卡上改"与"重说一遍"不同）。
    public enum Modality: String, Codable, Sendable, CaseIterable {
        case voice
        case text
        case receipt
        case manual
        case siri
        case unknown

        public var title: String {
            switch self {
            case .voice: return "语音"
            case .text: return "打字"
            case .receipt: return "拍照"
            case .manual: return "手动"
            case .siri: return "Siri"
            case .unknown: return "未知"
            }
        }
    }
}

/// 一个字段的前后变化 + 它是谁定的。
public struct FieldChange: Hashable, Codable, Sendable {
    public let field: String
    public let before: String?
    public let after: String?
    /// `before` 的来源：是 AI 猜的，还是规则/用户给的？
    ///
    /// **必须有这个标记**：只有"AI 猜错被改"才算监督信号。
    /// 把"用户自己打错又改掉"也算进来，会让系统学到一堆与 AI 无关的噪声。
    public let origin: Origin
    /// 预测时的**数值置信度**（0-1；旧数据/不适用时为 nil）。
    ///
    /// 为什么要有它：标定（备忘录第 9 项）需要"按置信度分桶的用户修改率"。
    /// 只记"猜了什么/改成了什么"而没有"当时把握多少"，0.5 和 0.9 的错无法区分，
    /// 阈值（如云端补全的 0.7）就永远是拍脑袋。可选字段：旧行 JSON 缺键解码为 nil。
    public let confidence: Double?

    public init(field: String, before: String?, after: String?, origin: Origin, confidence: Double? = nil) {
        self.field = field
        self.before = before
        self.after = after
        self.origin = origin
        self.confidence = confidence
    }

    public enum Origin: String, Codable, Sendable {
        /// AI（含端侧/云端模型）给出的
        case aiPrediction
        /// 确定性规则给出的
        case rule
        /// 用户自己给的
        case user
    }
}
