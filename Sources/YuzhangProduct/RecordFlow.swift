import Foundation
import YuzhangAI
import YuzhangDomain
import YuzhangFinance

// **记账会话**：从"说一句话"到"确认入账"的状态机。
//
// ## 为什么把它从视图模型里抽出来
//
// 此前这段逻辑住在 `AppModel` 里，而 `AppModel` 直接 `new` 具体类型
// （`LedgerStore` / `FinancialAPI` / `UserDefaults`）、又标着 `@MainActor`，
// 于是**整条链测不到**——只能靠用户在真机上撞。
//
// 实测撞出来的两个缺陷都出在这条链上：
//   · 「知道了 / 不用了」点了没反应（提前 return）；
//   · 确认卡不能改日期（补记昨天的账）。
//
// 抽出来之后，链路的每一步都成了**纯数据变换**，可以被测试完整覆盖。

/// 纯数据变换，**刻意不加 `@MainActor`**：加了它这些方法就只能在主线程调用，
/// 测试与非 UI 调用点都被迫跟着改隔离域——而它们本身不碰任何 UI 状态。
public enum RecordFlow {
    /// 队列里的一条待确认草稿（这条链的**状态载体**）。
    public struct PendingDraft: Identifiable, Sendable {
        public let id: UUID
        public var draft: TransactionDraft
        /// 原始输入（确认时作为幂等键与学习信号）。
        public var raw: String
        public var source: TransactionSource
        public var receiptPath: String?
        /// 小票分类拆分（空 = 不拆）。
        public var splits: [CategorySplit]
        public var splitItemCount: Int
        /// 明细合计与总额对不上而放弃了拆分——界面要如实说。
        public var splitsAbandoned: Bool
        /// 从话里认出 / 计划继承 / 用户手选的归属。
        public var beneficiaryName: String?
        public var beneficiaryTagID: BeneficiaryTagID?
        /// 用户明确去掉了标签（确认时不写归属）。
        public var suppressBeneficiary: Bool
        /// 来自重复计划的那一期。
        public var recurringPlanID: RecurringPlanID?
        public var periodKey: String?
        /// 云端智能分类的候选（置顶两猜）。空 = 没跑云端或云端不可用——
        /// 展示层据此显示「也可能是 Y」，用户点一下即换。
        public var categoryGuesses: [CategoryGuess] = []
        /// 云端给出的一句话理由（界面展示用）。
        public var categoryReason: String?

        /// 来自重复计划（界面标注"计划生成"）。
        public var isFromPlan: Bool { recurringPlanID != nil }

        /// 是否**需要落库的拆分**。
        public var hasSplits: Bool { !splits.isEmpty }

        public init(
            id: UUID = UUID(), draft: TransactionDraft, raw: String,
            source: TransactionSource = .text, receiptPath: String? = nil,
            splits: [CategorySplit] = [], splitItemCount: Int = 0, splitsAbandoned: Bool = false,
            beneficiaryName: String? = nil, beneficiaryTagID: BeneficiaryTagID? = nil,
            suppressBeneficiary: Bool = false,
            recurringPlanID: RecurringPlanID? = nil, periodKey: String? = nil
        ) {
            self.id = id
            self.draft = draft
            self.raw = raw
            self.source = source
            self.receiptPath = receiptPath
            self.splits = splits
            self.splitItemCount = splitItemCount
            self.splitsAbandoned = splitsAbandoned
            self.beneficiaryName = beneficiaryName
            self.beneficiaryTagID = beneficiaryTagID
            self.suppressBeneficiary = suppressBeneficiary
            self.recurringPlanID = recurringPlanID
            self.periodKey = periodKey
        }
    }

    /// 用户改草稿字段（金额 / 分类 / 账户 / **日期**）。
    ///
    /// 与确认卡上的四处可编辑项一一对应。**日期是后加的**：
    /// 用户实测反馈"我昨天忘记停车费了，今天补记……或者输出后我可以改日期"。
    public static func update(
        _ entry: inout PendingDraft,
        amountMinor: Int64? = nil,
        categoryID: CategoryID? = nil,
        accountID: AccountID? = nil,
        date: Date? = nil
    ) {
        if let amountMinor, amountMinor > 0 {
            entry.draft.resolvedAmount = Money(
                unchecked: amountMinor, currency: entry.draft.resolvedAmount?.currency ?? .cny
            )
        }
        if let categoryID { entry.draft.resolvedCategoryID = categoryID }
        if let accountID { entry.draft.resolvedAccountID = accountID }
        if let date { entry.draft.resolvedDate = date }
    }

    /// 用户在卡上手动选/清除归属。
    ///
    /// 选具体标签 → 记为"手动选定"；选「未归属」→ 记为"明确取消"。
    /// 两者的区别很要紧：前者要**写回计划**，后者也要（"以后都别记归属"）。
    public static func setBeneficiary(
        _ entry: inout PendingDraft, tagID: BeneficiaryTagID?, name: String?
    ) {
        entry.beneficiaryTagID = tagID
        entry.beneficiaryName = name
        // 手动选过就不再算"用户想去掉"；选 nil 则明确表示"这笔不归属"
        entry.suppressBeneficiary = tagID == nil
    }

    /// 用户点掉标签（"这笔不分给谁"）。
    public static func suppressBeneficiary(_ entry: inout PendingDraft) {
        entry.suppressBeneficiary = true
        entry.beneficiaryTagID = nil
        entry.beneficiaryName = nil
    }

    /// 确认时要传给记账管线的归属覆盖（类型定义在 `FinancialAPI`，那里是调用点）。
    public static func beneficiaryOverride(
        for entry: PendingDraft
    ) -> FinancialAPI.BeneficiaryOverride {
        if let chosen = entry.beneficiaryTagID { return .assign(chosen) }
        return entry.suppressBeneficiary ? .cleared : .auto
    }

    /// 确认**之后**要做的旁路动作。
    ///
    /// 这些是历史上"静默丢失"的高发处（删掉一笔后拆分还活着、编辑一笔后归属没了），
    /// 所以把它们写成**显式步骤**：测试可以逐条断言"该做的都做了、不该做的没做"。
    public static func sideEffects(
        for entry: PendingDraft,
        recordedTransactionID: TransactionID,
        recordedBeneficiary: BeneficiaryTagID?
    ) -> [PendingSideEffect] {
        var effects: [PendingSideEffect] = []
        if entry.hasSplits {
            effects.append(.saveSplits(
                transactionID: recordedTransactionID, splits: entry.splits,
                itemCount: entry.splitItemCount
            ))
        }
        if entry.splitsAbandoned && !entry.hasSplits {
            // 明细没读准 → 不拆，但**要如实说**（不能假装拆了）
            effects.append(.noteSplitsAbandoned)
        }
        // 计划来的那一期：只在用户**明确表过态**时写回计划。
        // 否则只对当期生效——把一次性的说法固化成长期规则，
        // 等于替用户做了他没说过的决定。
        if let planID = entry.recurringPlanID,
           entry.beneficiaryTagID != nil || entry.suppressBeneficiary {
            effects.append(.writeBeneficiaryBackToPlan(
                planID: planID, tagID: entry.suppressBeneficiary ? nil : recordedBeneficiary
            ))
        }
        return effects
    }
}

/// 确认后的旁路动作（显式列出，便于测试逐条断言）。
public enum PendingSideEffect: Hashable, Sendable {
    case saveSplits(transactionID: TransactionID, splits: [CategorySplit], itemCount: Int)
    case noteSplitsAbandoned
    case writeBeneficiaryBackToPlan(planID: RecurringPlanID, tagID: BeneficiaryTagID?)
}

// MARK: - 编排（把"提交→确认→刷新"的时序变成可测的）

/// 记账编排依赖的**最小**能力集（协议注入，便于测试伪造）。
///
/// 为什么只声明这几个：依赖越小，测试里要伪造的东西越少，链路的边界也越清楚。
/// 之前这条链住在 `AppModel` 里、直接依赖具体类型，所以完全测不到。
@MainActor
public protocol RecordOrchestrationHost: AnyObject {
    var pendingDrafts: [RecordFlow.PendingDraft] { get set }
    /// 说一句话 → 草稿（含 AI 抽取与学习观察）。
    func makeDraft(from text: String) async throws -> TransactionDraft

    /// 一句话记多笔。默认退回单笔——宿主不实现也照常工作。
    func makeDrafts(from text: String) async throws -> [TransactionDraft]
    /// 云端分类候选（按批内 index）。nil = 本批没有云端增强。
    func categoryGuesses(forDraftAt index: Int, total: Int) -> [CategoryGuess]?
    func categoryReason(forDraftAt index: Int, total: Int) -> String?
    /// 确认入账。`beneficiary` 为归属覆盖。
    func record(
        _ draft: TransactionDraft, raw: String, source: TransactionSource,
        receiptPath: String?, beneficiary: FinancialAPI.BeneficiaryOverride
    ) async throws -> Transaction
    /// 执行一条旁路动作（拆分落库 / 写回计划 / 如实提示）。
    func apply(_ effect: PendingSideEffect, entry: RecordFlow.PendingDraft) async
    /// 提醒原文（用于从话里认归属、也让用户能核对"我到底说了什么"）。
    func beneficiaryName(in text: String) -> String?
    func beneficiaryTagID(named name: String) -> BeneficiaryTagID?
    /// 一句反馈。
    func notice(_ text: String, isError: Bool)
    /// 刷新账本与派生状态。
    func refreshAfterChange() async
}

@MainActor
public enum RecordOrchestration {
    /// 提交一句话：解析 → 入队（并把归属一起认出来）。
    ///
    /// 归属在这里就填好（而不是等到确认），因为**确认卡上要显示**"给儿子"——
    /// 用户得能看见系统认出了什么、并且能一键去掉。
    public static func submit(_ text: String, to host: RecordOrchestrationHost) async {
        do {
            let drafts = try await host.makeDrafts(from: text)
            let segments = drafts.count > 1
                ? ChineseRuleParser.splitIntoEntrySegments(text)
                : [text]
            for (index, draft) in drafts.enumerated() {
                // 多笔时每笔的原话是**它那一段**：学习与追溯都落在这一笔的语义上；
                // 单笔维持整句不变（追溯显示完整原话）。
                let raw = drafts.count > 1 && index < segments.count ? segments[index] : text
                var entry = RecordFlow.PendingDraft(draft: draft, raw: raw)
                if let name = host.beneficiaryName(in: raw) {
                    entry.beneficiaryName = name
                    entry.beneficiaryTagID = host.beneficiaryTagID(named: name)
                }
                if let guesses = host.categoryGuesses(forDraftAt: index, total: drafts.count) {
                    entry.categoryGuesses = guesses
                    entry.categoryReason = host.categoryReason(forDraftAt: index, total: drafts.count)
                }
                host.pendingDrafts.append(entry)
            }
            if drafts.count > 1 {
                host.notice("识别到 \(drafts.count) 笔，已入待确认队列（记得逐笔看一眼金额）。", isError: false)
            }
        } catch {
            host.notice(RecordErrorMessage.text(for: error, input: text), isError: true)
        }
    }

    /// 确认队列里某一笔：记账 → 旁路 → 出队 → 刷新。
    ///
    /// 时序是刻意的：
    ///   1. **先记账**（真值优先，INV-01）；
    ///   2. 再执行旁路（拆分/写回计划/如实提示）——它们是"解释"，失败不该让用户以为记账失败；
    ///   3. 然后才出队（记账失败时**保留**在队列里，用户可以重试）；
    ///   4. 最后刷新。
    ///
    /// 返回是否成功（失败的草稿仍在队列里）。
    @discardableResult
    public static func confirm(
        _ entryID: UUID, in host: RecordOrchestrationHost
    ) async -> Bool {
        guard let entry = host.pendingDrafts.first(where: { $0.id == entryID }) else { return false }
        do {
            let recorded = try await host.record(
                entry.draft, raw: entry.raw, source: entry.source,
                receiptPath: entry.receiptPath,
                beneficiary: RecordFlow.beneficiaryOverride(for: entry)
            )
            for effect in RecordFlow.sideEffects(
                for: entry, recordedTransactionID: recorded.id,
                recordedBeneficiary: recorded.beneficiaryTagID
            ) {
                await host.apply(effect, entry: entry)
            }
            host.pendingDrafts.removeAll { $0.id == entryID }
            await host.refreshAfterChange()
            return true
        } catch {
            // **保留在队列里**：失败还报成功是最伤的（用户以为记上了）
            host.notice(RecordErrorMessage.text(for: error, input: entry.raw), isError: true)
            return false
        }
    }

    /// 批量确认：**与逐笔确认走同一套旁路**。
    ///
    /// 此前这里只做了记账 + 建重复计划，漏掉拆分落库与归属写回计划，
    /// 导致两个入口结果不一致（用户看不出为什么）。
    /// 返回失败条数（失败的草稿保留在队列里）。
    @discardableResult
    public static func confirmAll(in host: RecordOrchestrationHost) async -> Int {
        let entries = host.pendingDrafts
        var failed: [UUID] = []
        for entry in entries {
            do {
                let recorded = try await host.record(
                    entry.draft, raw: entry.raw, source: entry.source,
                    receiptPath: entry.receiptPath,
                    beneficiary: RecordFlow.beneficiaryOverride(for: entry)
                )
                for effect in RecordFlow.sideEffects(
                    for: entry, recordedTransactionID: recorded.id,
                    recordedBeneficiary: recorded.beneficiaryTagID
                ) {
                    await host.apply(effect, entry: entry)
                }
            } catch {
                failed.append(entry.id)
                host.notice(RecordErrorMessage.text(for: error, input: entry.raw), isError: true)
            }
        }
        // 成功的出队，失败的留下（可重试）
        host.pendingDrafts.removeAll { !failed.contains($0.id) }
        await host.refreshAfterChange()
        return failed.count
    }
}

/// 记账错误 → 用户能据此行动的一句话。
///
/// 抽成独立类型以便**可测**：这类文案错了（例如把"缺金额"说成"网络错误"）
/// 会直接让用户做出错误动作，而它此前散在 App 层、没有测试。
public enum RecordErrorMessage {
    public static func text(for error: Error, input: String) -> String {
        if let pipelineError = error as? RecordPipelineError {
            switch pipelineError {
            case .missingAmount:
                return "这句话里没听出金额。补一句「\(input) 12」这样就行。"
            case .missingAccount:
                return "没有可用账户。去「我的」里加一个，或用「现金」。"
            case .accountHintNotFound(let hint):
                return "没找到「\(hint)」这个账户。换成已有账户，或先去「我的」里建一个。"
            case .missingMerchantResolution:
                return "没能确定这笔是买什么的（商户缺失）。补一句消费内容再记一次。"
            case .notReady:
                return "还在启动中，稍等一下再记这一笔（不要重复输入）。"
            case .fxRateUnavailable(let from, let to):
                return "暂时拿不到 \(from.rawValue) → \(to.rawValue) 的汇率（离线时会这样）。"
                    + "连上网再记一次，或先按本币记。"
            case .ledgerIncomplete(let reason):
                // 对账要基于完整余额：坏数据没修好之前算出来的差额会把错账写进账本。
                return "账本里还有没修好的数据（\(reason)），先别对账——修好后再试，数字才准。"
            case .sideWriteFailed(let what):
                // 如实：账已经记下了，没存上的是附加意图；重试走幂等键不会重复记账。
                return "账已经记下了，但\(what)。再试一次即可（不会重复记账）。"
            }
        }
        return "没能记下这一笔：\(error.localizedDescription)"
    }
}

// MARK: - 多笔默认实现

// 默认退回**单笔**：宿主不实现 `makeDrafts` 时，行为与历史完全一致。
// AppModel 用 `api.drafts(from:)` 覆盖后，「午饭 30，晚饭 55」才真正拆成两笔。
public extension RecordOrchestrationHost {
    func makeDrafts(from text: String) async throws -> [TransactionDraft] {
        [try await makeDraft(from: text)]
    }
    /// 云端分类候选默认空（宿主不接云端 AI 时，卡片不显示「也可能是」）。
    func categoryGuesses(forDraftAt index: Int, total: Int) -> [CategoryGuess]? { nil }
    func categoryReason(forDraftAt index: Int, total: Int) -> String? { nil }
}
