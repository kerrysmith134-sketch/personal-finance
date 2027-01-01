import Foundation
import YuzhangDomain
import YuzhangShared

// **修正传感器**：把"AI 猜了什么 / 用户改成了什么"变成一条 `LearningEvent`。
//
// 为什么这件事值得单独一个文件：它是整个自学习系统的**进料口**。
// 进料口错了，后面所有洞见都是错的——而且错得很隐蔽（报表上看不出来，
// 只表现为"越学越偏"）。所以这里只做一件事，并且把口径写得毫无歧义。

public enum CorrectionSensor {
    /// 比较「AI/规则给出的初步抽取」与「用户实际确认的值」，产出观察事件。
    ///
    /// - Parameters:
    ///   - predicted: 进入确认环节时的抽取结果（AI 与规则的混合产物）
    ///   - confirmed: 用户确认时生效的值（可能就是原值 = 没改）
    ///   - categoryName: 用户最终确认的分类名（`TransactionExtraction` 里存的是名字）
    /// - Returns: 一条事件。**没有 AI 参与的字段不计入**（它们不是监督信号）。
    public static func observe(
        predicted: TransactionExtraction,
        confirmed: ConfirmedValues,
        occurredAt: Date,
        modality: LearningEvent.Modality,
        subject: LearningEvent.Subject = .utterance
    ) -> LearningEvent {
        var changes: [FieldChange] = []

        // 金额：**只有 AI 参与过**才记为监督信号。
        // 判据用 `aiProposedAmount`（由调用方在 AI 真给过金额时置为 true）——
        // 若只看"前后不同"，用户自己输错又改掉也会被算成 AI 的错。
        if let predictedAmount = predicted.amount?.minorUnits, confirmed.aiProposedAmount {
            if let finalAmount = confirmed.amountMinor, finalAmount != predictedAmount {
                changes.append(FieldChange(
                    field: "amount", before: String(predictedAmount), after: String(finalAmount),
                    origin: .aiPrediction
                ))
            } else {
                changes.append(FieldChange(
                    field: "amount", before: String(predictedAmount), after: String(predictedAmount),
                    origin: .aiPrediction
                ))
            }
        }

        // 分类：AI 给过分类建议（无论规则还是模型）就记，才能回答"分类老要改吗"。
        // **并带上"这条建议是不是来自学到的词"**——否则挖矿时分不出
        // "内置词典判错"与"我学到的词错了"，而这两者该收到完全不同的处置
        // （前者改进解析，后者收窄/撤销那条学习）。
        if confirmed.aiProposedCategory {
            // before 取**展示给用户的预测**（presentedCategoryName）：
            // auto-adopt / 建议采纳会把展示值换成 AI 分类——取原始抽取值的话，
            // "AI 改判后用户同意"会被记成一次纠正（修改率虚高 + 归咎对象错成规则值）。
            let displayedBefore = confirmed.displayedCategoryName ?? predicted.category
            changes.append(FieldChange(
                field: InsightEngine.fieldName("category", learnedKeyword: confirmed.learnedKeyword),
                before: displayedBefore,
                after: confirmed.categoryName,
                origin: .aiPrediction,
                // 预测时的数值置信度：标定（第 9 项）要"按置信度分桶的修改率"，
                // 没有它，0.5 的错和 0.9 的错无法区分，阈值永远靠拍脑袋。
                confidence: predicted.confidence.value
            ))
        }

        // 商户：同上
        if confirmed.aiProposedMerchant {
            changes.append(FieldChange(
                field: "merchant",
                before: predicted.merchant,
                after: confirmed.merchantName,
                origin: .aiPrediction
            ))
        }

        // 收支方向：AI 参与了才记（方向错是最贵的错，单独成一类信号）
        if confirmed.aiProposedType, let predictedType = predicted.type {
            changes.append(FieldChange(
                field: "type",
                before: predictedType.rawValue,
                after: confirmed.type.rawValue,
                origin: .aiPrediction
            ))
        }

        return LearningEvent(
            occurredAt: occurredAt,
            subject: subject,
            changes: changes,
            provenance: .observation,
            modality: modality
        )
    }

    /// 用户实际确认的值 + **哪些字段是 AI 参与过的**。
    ///
    /// `aiProposed*` 这一组标记是这个结构存在的理由：
    /// 没有它们，就无法区分"AI 猜错了"与"用户自己改了自己"，
    /// 而后者被算进来会让系统学出一堆与 AI 无关的噪声。
    public struct ConfirmedValues: Sendable, Equatable {
        public let amountMinor: Int64?
        public let categoryName: String?
        public let merchantName: String?
        public let type: TransactionType
        public let aiProposedAmount: Bool
        public let aiProposedCategory: Bool
        public let aiProposedMerchant: Bool
        public let aiProposedType: Bool
        /// 这条分类建议是否来自**用户学到的词**（是的话记下是哪个词）。
        public let learnedKeyword: String?
        /// 确认卡上**展示给用户的**分类预测（auto-adopt / 建议采纳后的名字）。
        /// nil = 未切换过，before 退回原始抽取值。
        public let displayedCategoryName: String?

        public init(
            amountMinor: Int64?,
            categoryName: String?,
            merchantName: String?,
            type: TransactionType,
            aiProposedAmount: Bool,
            aiProposedCategory: Bool,
            aiProposedMerchant: Bool,
            aiProposedType: Bool,
            learnedKeyword: String?,
            displayedCategoryName: String? = nil
        ) {
            self.amountMinor = amountMinor
            self.categoryName = categoryName
            self.merchantName = merchantName
            self.type = type
            self.aiProposedAmount = aiProposedAmount
            self.aiProposedCategory = aiProposedCategory
            self.aiProposedMerchant = aiProposedMerchant
            self.aiProposedType = aiProposedType
            self.learnedKeyword = learnedKeyword
            self.displayedCategoryName = displayedCategoryName
        }
    }

    /// 从 `TransactionSource` 映射到学习维度。
    ///
    /// 为什么不用 `TransactionSource` 本身：学习关心的维度与"记账来源"大体一致但**可以更细**，
    /// 且 Domain 层的 `LearningEvent` 不该被 UI 的枚举绑死。
    public static func modality(for source: TransactionSource) -> LearningEvent.Modality {
        switch source {
        case .voice: return .voice
        case .text: return .text
        case .receipt: return .receipt
        case .siri: return .siri
        case .manual, .recurring, .importing: return .manual
        }
    }
}

/// 「系统在我身上学到了什么」——给用户看的**自进化自述**。
///
/// 存在的理由：一个会自我改进的系统，如果说不清"它到底改了什么"，
/// 用户只能选择盲目信任或干脆不用。所以每个结论都要能追到**证据**与**回测结果**。
public struct SelfEvolutionReport: Sendable {
    public let insights: [Insight]
    public let backtests: [BacktestResult]
    /// 已经被采纳并生效的提案（可撤销）。
    public let appliedCount: Int

    public init(insights: [Insight], backtests: [BacktestResult], appliedCount: Int) {
        self.insights = insights
        self.backtests = backtests
        self.appliedCount = appliedCount
    }

    /// 需要用户注意的（变差了，建议撤销）——这一项**必须显眼**，
    /// 因为它是"允许自己出错但必须发现"的唯一出口。
    public var regressions: [BacktestResult] { backtests.filter(\.shouldRevert) }

    /// 一句话自述（首页/我的页顶部用）。
    ///
    /// 判断顺序是刻意的：**先看"已经改好的"**，再看"还在观察的"。
    /// 反过来的话会出现一个很别扭的表述错误——改动生效后错误率自然降到门槛以下，
    /// 那条洞见随之消失，于是自述把"**已经改好了**"讲成"**样本还不够**"
    /// （实测踩到：出错误率 80%→10% 后，界面却说"我还在观察"）。
    public var headline: String {
        if !regressions.isEmpty {
            return "我改过 \(appliedCount) 处，其中 \(regressions.count) 处反而变差了，建议撤回。"
        }
        let improved = backtests.filter { $0.verdict == .improved }.count
        if improved > 0 {
            let remaining = insights.count
            return remaining > 0
                ? "我已经验证改进了 \(improved) 处；另外还发现 \(remaining) 条习惯在观察中。"
                : "我已经验证改进了 \(improved) 处（原来常出错的地方现在稳定了）。"
        }
        if !backtests.isEmpty {
            // 应用过但还没验证出效果：如实说"还在看结果"，不吹成成功
            return "我改过 \(appliedCount) 处，正在看改动有没有真的减少出错。"
        }
        if insights.isEmpty {
            return "还在观察你的习惯（样本还不够，我不会急着下结论）。"
        }
        return "我发现了 \(insights.count) 条你的习惯，还没改动任何行为。"
    }
}


/// 自进化的**装配**：从观察事件 → 洞见 → 回测 → 给用户看的自述。
///
/// 为什么单独一层：`InsightEngine`（纯函数）与 `Backtester`（纯函数）各自可测，
/// 但"把存储里的东西按正确口径喂进去"是另一件事，且它容易悄悄错
/// （例如回测时忘了排除已撤销的改动）。所以单独一层、单独测。
public enum SelfEvolutionEngine {
    public static func report(
        observer: any LearningObserver,
        now: Date = Date()
    ) async -> SelfEvolutionReport {
        // 读失败不能假装"没有学习记录"（那会得出"没什么可学的"的假结论）——留痕后按空处理，
        // 调用方据日志/诊断可知这份报告不完整。
        let events: [LearningEvent]
        let applications: [LearningApplication]
        do {
            events = try await observer.fetchLearningEvents(since: nil, limit: 20_000)
        } catch {
            YuzhangLog.warning("读取学习事件失败（本次自进化报告不完整）：\(error)")
            events = []
        }
        do {
            applications = try await observer.fetchLearningApplications()
        } catch {
            YuzhangLog.warning("读取学习应用记录失败（本次自进化报告不完整）：\(error)")
            applications = []
        }
        // 生效中的改动 → 交给挖矿层做窗口切分（否则"已经修好的弱点"会被当成"没问题"）。
        // 一个洞见 id 出现多次时取**最近**一次生效时刻（应用—撤销—再应用 的情形）。
        var appliedAt: [String: Date] = [:]
        for application in applications where application.revertedAt == nil {
            appliedAt[application.insightID] = max(
                appliedAt[application.insightID] ?? .distantPast, application.appliedAt
            )
        }
        let insights = InsightEngine.mine(events: events, appliedChanges: appliedAt)

        // 回测只针对**真正应用过且未撤销**的提案——
        // 撤销过的再测一次没有意义（它已经不生效了），会把"当前状态"讲错。
        //
        // 注意：即使那条洞见**现在已经不成立**（样本变了、规律消失），
        // 也要回测——回测问的是"改了之后有没有变好"，与"现在还能不能挖出这条洞见"无关。
        // 所以这里直接用应用时记下的 `target` 与 `measuredField`，不依赖 `insights`。
        let active = applications.filter { $0.revertedAt == nil }
        let backtests = active.map { application in
            Backtester.evaluate(
                insightID: application.insightID, events: events,
                appliedAt: application.appliedAt,
                measuredField: application.measuredField
                    ?? insights.first { $0.id == application.insightID }?.proposal?.measuredField,
                measuredModality: application.measuredModality,
                target: application.target
            )
        }
        _ = now
        return SelfEvolutionReport(
            insights: insights, backtests: backtests, appliedCount: active.count
        )
    }
}
