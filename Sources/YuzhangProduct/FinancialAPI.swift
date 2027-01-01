import Foundation
import YuzhangDomain
import YuzhangFinance
import YuzhangAI
import YuzhangShared

// Financial API（Product → 内核的统一入口，docs/01 §7 架构图；UI 永不直接碰 Repository，INV-04）。

/// 首页状态（Home = State，首卡 Safe-to-Spend）。
public struct HomeState: Sendable {
    public enum EstimateDisplay: Sendable, Equatable {
        case exact(Int64)         // ¥X（精确）
        case approximate(Int64)   // 约 ¥X
        case unavailable          // 暂无法可靠估算

        /// 数值（不可估算时为 nil）。用于把首页卡上这**同一个数**传给别的入口
        /// （如 Ask 回答"还能花多少"），避免同一件事两处各算一遍而口径漂移。
        public var minorValue: Int64? {
            switch self {
            case .exact(let value), .approximate(let value): return value
            case .unavailable: return nil
            }
        }
    }

    public let monthSpentMinor: Int64
    public let monthIncomeMinor: Int64
    /// 上月流水（nil = 无上月数据/未装配）：本月为 0 时补上下文，让 0 变得可解释。
    public let lastMonthExpenseMinor: Int64?
    public let lastMonthIncomeMinor: Int64?
    public let safeToSpend: EstimateDisplay
    public let headline: String?      // AI Brief 第一行（「一切正常」可为 nil 摘要）
    public let ledgerVersion: Int64
    /// 额度被扣减项吃光的解释（结果 ≤0 时 UI 必须说明原因）
    public let explanation: SafeToSpendEngine.Explanation?

    public init(
        monthSpentMinor: Int64, monthIncomeMinor: Int64,
        lastMonthExpenseMinor: Int64? = nil, lastMonthIncomeMinor: Int64? = nil,
        safeToSpend: EstimateDisplay, headline: String?, ledgerVersion: Int64,
        explanation: SafeToSpendEngine.Explanation? = nil
    ) {
        self.monthSpentMinor = monthSpentMinor
        self.monthIncomeMinor = monthIncomeMinor
        self.lastMonthExpenseMinor = lastMonthExpenseMinor
        self.lastMonthIncomeMinor = lastMonthIncomeMinor
        self.safeToSpend = safeToSpend
        self.headline = headline
        self.ledgerVersion = ledgerVersion
        self.explanation = explanation
    }

    /// 卡片底部"扣减说明"该说什么；**nil = 不显示**。
    ///
    /// 为什么抽成属性而不是让视图自己判断：这条规则决定"**什么时候能摆出算好的数**"，
    /// 而它曾出过矛盾——`compute()` 在义务未知时返回 `.insufficientData`（拒绝给数字），
    /// `explain()` 却照样算出扣减明细，于是一边"暂无法可靠估算"、一边"已优先留出 ¥2.30"。
    /// 抽成纯属性后，这条规则可被单测锁住（`SafeToSpendFootnoteTests`）。
    public var deductionFootnote: String? {
        guard let explanation, explanation.isClamped else { return nil }
        // **拒绝给数字时不摆扣减明细**：那一串数正是被拒绝发布的估算，摆出来等于自相矛盾。
        guard case .unavailable = safeToSpend else {
            let top = explanation.deductions.prefix(2)
                .map { "\($0.label) \(YZMoney.format(minor: $0.minor, approximate: true))" }
                .joined(separator: " · ")
            // 截断到 0 却没有可列的扣减项（新用户常见）——不能留半句话。
            return top.isEmpty ? "可用现金不足，先按 0 计" : "已优先留出：\(top)"
        }
        return nil
    }

    /// 拒绝给数字时的引导语（告诉用户怎么才能拿到估算）。
    ///
    /// 文案必须与引擎的**真实门槛**一致（此前写"记满一周、设现金底线"——
    /// 一周不够（引擎要 30 天历史或识别到固定支出），设现金底线也不解锁任何闸门，
    /// 是两条假承诺；用户照做后依旧看不到数字，只会认为功能坏了）。
    public var unavailableGuidance: String? {
        guard case .unavailable = safeToSpend else { return nil }
        return "继续记账约 30 天（或出现房租、订阅这类固定支出）后，这里就能给出估算。"
    }

    /// 本月一笔都没记时的流水行上下文（nil = 正常显示本月流水）。
    ///
    /// 月初/新装机时「本月已支出 ¥0 · 收入 ¥0」是对的，但用户会读成
    /// "数据没接上"（实测反馈）。有上月数据时补一句上月实况，让 0 变得可解释。
    public var zeroMonthContext: String? {
        guard monthSpentMinor == 0, monthIncomeMinor == 0 else { return nil }
        guard let lastExpense = lastMonthExpenseMinor, lastExpense > 0
                || (lastMonthIncomeMinor ?? 0) > 0 else { return nil }
        var text = "本月尚无记账"
        text += " · 上月支出 \(YZMoney.format(minor: lastExpense))"
        if let lastIncome = lastMonthIncomeMinor, lastIncome > 0 {
            text += " · 收入 \(YZMoney.format(minor: lastIncome))"
        }
        return text
    }
}

/// Product 层统一门面：记账 / 首页状态 / Ask。
public final class FinancialAPI: Sendable {
    public let pipeline: RecordPipeline
    public let agent: TransactionAgent
    public let clock: YuzhangClock
    public let timeZone: TimeZone
    public let calendar: Calendar

    public init(
        pipeline: RecordPipeline, agent: TransactionAgent,
        clock: YuzhangClock, timeZone: TimeZone
    ) {
        self.pipeline = pipeline
        self.agent = agent
        self.clock = clock
        self.timeZone = timeZone
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        self.calendar = cal
    }

    // MARK: Tell（解析 → Draft）

    /// 说一句话 → 草稿。
    ///
    /// **`categories` 必须传进来**：模型要"优先复用已有分类"，就得看见清单；
    /// 不给清单时它只能猜名字，猜错就落到「其他」——那正是"分类不够智能"的一半原因。
    ///
    /// `allowNewCategories` 由 App 决定（用户开启 AI 且授权了自动分类时才为 true）：
    /// 允许模型在清单里找不到合适分类时**建议新建**，而不是硬塞进「其他」。
    public func draft(
        from rawInput: String,
        categories: [CategoryOption] = [],
        allowNewCategories: Bool = false
    ) async throws -> TransactionDraft {
        let extraction = await agent.extract(
            rawInput, categories: categories, proposeNewCategories: allowNewCategories
        )
        return try await pipeline.draft(fromResolved: extraction, rawInput: rawInput)
    }

    /// 归属覆盖（用户在确认卡上明确表过态时用）。
    public enum BeneficiaryOverride: Sendable, Equatable {
        /// 不干预：由管线从原话里认（"给儿子买书"→儿子）。
        case auto
        /// 明确归到**这个 ID**。
        ///
        /// **按 ID 而不是按名字**：名字可能被用户改过，也可能出现同名竞争；
        /// 按名字再查一次等于把"用户已经选定的事实"重新变成一次猜测。
        case assign(BeneficiaryTagID)
        /// 明确取消归属（用户点掉了标签）。
        case cleared
    }

    /// 余额校准（对账）：用户声明实际余额，差额用一笔 adjustment 记录。
    /// 方向由差额符号算出；「改余额不进收支」的口径由统计引擎保证。
    /// 一句话记多笔：「午饭 30，晚饭 55」→ 两笔草稿（单句行为完全不变）。
    public func drafts(from text: String) async throws -> [TransactionDraft] {
        try await pipeline.draftEntries(from: text)
    }

    /// 多笔记账的**完整结果**：草稿 + 没能解析出来的片段（B-01）。
    /// 调用方必须把 `skippedSegments` 告诉用户——否则"午饭 30，打车"只会出现一笔，
    /// 用户以为都记下了。
    public func draftsReporting(from text: String) async throws -> RecordPipeline.EntryDraftingResult {
        try await pipeline.draftEntriesReporting(from: text)
    }

    public func calibrateBalance(
        accountID: AccountID,
        expectedMinor: Int64,
        note: String? = nil
    ) async throws -> RecordPipeline.CalibrationOutcome {
        try await pipeline.calibrateBalance(accountID: accountID, expectedMinor: expectedMinor, note: note)
    }

    /// 确认入账的**结构化结果**。
    ///
    /// 为什么不能只返回 `Transaction`（审计 A-25）：用户在确认卡上明确选了「归属」，
    /// 写入失败时此前用 `try?` 吞掉、仍然返回成功——**用户选定的事实被静默丢弃**，
    /// 而调用方以为一切都好。归属是属性、记账是事实，两者必须分开报告。
    public struct ConfirmOutcome: Sendable {
        public enum Enrichment: Sendable, Equatable {
            /// 没有附加写入（`.auto`，或本来就没有归属要写）
            case notRequested
            /// 附加写入成功
            case applied
            /// 账已记下，但附加写入失败（必须告知用户，并可只重试附加部分）
            case failed(String)
        }
        public let transaction: Transaction
        public let enrichment: Enrichment

        public init(transaction: Transaction, enrichment: Enrichment) {
            self.transaction = transaction
            self.enrichment = enrichment
        }
    }

    public func confirm(
        _ draft: TransactionDraft,
        rawInput: String,
        source: TransactionSource,
        receiptPath: String? = nil,
        beneficiary: BeneficiaryOverride = .auto
    ) async throws -> Transaction {
        try await confirmDetailed(
            draft, rawInput: rawInput, source: source,
            receiptPath: receiptPath, beneficiary: beneficiary
        ).transaction
    }

    /// 确认入账，并把"账记下了没有 / 归属写上了没有"分开报告。
    public func confirmDetailed(
        _ draft: TransactionDraft,
        rawInput: String,
        source: TransactionSource,
        receiptPath: String? = nil,
        beneficiary: BeneficiaryOverride = .auto
    ) async throws -> ConfirmOutcome {
        // 用户明确去掉标签时，先标明"这笔不归属"，管线里就**跳过**从原话再认一次。
        // 有这一步，"去掉"才真的生效——否则界面点掉了、库里还是写上了，比不给按钮更糟。
        let skipAutoBeneficiary = beneficiary == .cleared
        let transaction = try await pipeline.confirm(
            draft, rawInput: rawInput, source: source, receiptPath: receiptPath,
            skipAutoBeneficiary: skipAutoBeneficiary
        )
        switch beneficiary {
        case .assign(let tagID):
            // 精确落到用户选的那个 ID。标签若在确认前被删掉，外键会拒绝 →
            // **不吞错**：记账本身已成功（这是事实），但归属失败必须回报给调用方。
            do {
                try await pipeline.beneficiaries.setBeneficiary(transactionID: transaction.id, tagID: tagID)
                let refreshed = (try? await pipeline.ledger.fetchTransaction(transaction.id)) ?? transaction
                return ConfirmOutcome(transaction: refreshed, enrichment: .applied)
            } catch {
                return ConfirmOutcome(transaction: transaction, enrichment: .failed(String(describing: error)))
            }
        case .cleared:
            do {
                try await pipeline.beneficiaries.setBeneficiary(transactionID: transaction.id, tagID: nil)
                return ConfirmOutcome(transaction: transaction, enrichment: .applied)
            } catch {
                return ConfirmOutcome(transaction: transaction, enrichment: .failed(String(describing: error)))
            }
        case .auto:
            return ConfirmOutcome(transaction: transaction, enrichment: .notRequested)
        }
    }

    // MARK: Home
    //
    // `homeState(...)` 曾在这里**第二次实现**首页状态（Safe-to-Spend 的口径有两份），
    // 后来改为委托 `SafeToSpendInputBuilder`。它现在**全仓无调用**，
    // 且与 `AppModel.homeState`（同名、不同来源）容易混淆——
    // 任何未来调用者都会静默拿到"看起来一样"的状态对象。
    // 已删除：唯一的装配点是 `SafeToSpendInputBuilder`，
    // 有守护测试 `testSafeToSpendInputAssembledOnlyInBuilder` 锁死这条铁律。

    // MARK: Ask（先计算再解释）

    public func ask(
        _ question: String,
        transactions: [Transaction],
        categories: [CategoryRecord],
        safeToSpendMinor: Int64? = nil
    ) -> FinancialAnswer {
        let context = AskContext(
            transactions: transactions, categories: categories,
            currency: .cny, timeZone: timeZone,
            // 首页「可放心使用」卡上的同一个数字：Ask 回答"还能花多少"必须与卡片一致，
            // 不允许在 Ask 里另算一遍（同一件事两处各算一遍迟早对不上）。
            safeToSpendMinor: safeToSpendMinor
        )
        return AskEngine.answer(question, context: context, reference: clock.now(), calendar: calendar)
    }
}

// MARK: - 失败原因讲人话

/// 把底层错误翻成用户能看懂、且**能据此行动**的一句话。
///
/// 为什么需要：用户看到的是 `确认失败：transferRequiresDestination` 这种枚举名时，
/// 既不知道发生了什么、也不知道该做什么。记账失败是高频路径，文案必须可操作。
public enum RecordErrorCopy {
    public static func message(for error: Error, input: String? = nil) -> String {
        if let pipelineError = error as? RecordPipelineError {
            switch pipelineError {
            case .missingAmount:
                return "没听出金额。可以说「咖啡 35」这样带金额的。"
            case .missingAccount:
                return "还没选账户。先在「我的」里加一个账户（比如「现金」）。"
            case .accountHintNotFound(let hint):
                return "没找到「\(hint)」这个账户。可以在「我的」里添加，或直接说默认账户。"
            case .missingMerchantResolution:
                return "这笔没解析出商户，请补一句说明（例如「星巴克咖啡 35」）。"
            case .fxRateUnavailable(let from, let to):
                return "暂时拿不到 \(from.rawValue) → \(to.rawValue) 的汇率（离线时会这样）。连上网再记一次，或先按本币记。"
            case .notReady:
                return "还在启动中，稍等一下再记这一笔（不要重复输入）。"
            case .ledgerIncomplete(let reason):
                return "账本里还有没修好的数据（\(reason)），先别对账——修好后再试，数字才准。"
            case .sideWriteFailed(let what):
                // 如实：账已经记下了（这是事实），没存上的是附加意图；重试走幂等键不会重复记账。
                return "账已经记下了，但\(what)。再试一次即可（不会重复记账）。"
            }
        }
        // 账本层的错误也是**类型化**的：直接按 case 翻，别靠字符串匹配
        // （字符串匹配一旦漏一个分支，用户看到的就是枚举名，例如 idempotencyConflict）。
        if let ledgerError = error as? LedgerError {
            switch ledgerError {
            case .idempotencyConflict:
                return "这句话今天已经记过了（同一笔不会重复入账）。"
            case .splitTotalMismatch(let expected, let actual):
                // 说清两个数：用户看到"对不上"才知道怎么办（少记/多记了哪一条）
                return "小票明细合计 \(formatMinor(actual)) 与总额 \(formatMinor(expected)) 对不上，已按单一分类记下。你可以手动改分类。"
            case .accountNotFound:
                return "这个账户不存在了（可能刚被清空）。换一个账户再试，或在「我的」里加一个。"
            case .adjustmentNeedsDirectionWithoutDestination:
                return "余额校准缺了方向或多了对方账户，这次没有写入。再试一次，或反馈给我们。"
            case .accountArchived:
                return "这个账户已停用，换一个账户再记。"
            case .currencyMismatchWithAccount(let expected, let actual):
                return "账户是 \(expected.rawValue)，这笔是 \(actual.rawValue)。换成对应币种的账户，或按本币记。"
            case .idempotencyHitVoidedRecord:
                return "这条之前被冲销或删除了，不能当作本次成功。改一下内容、或稍后再记一笔新的。"
            case .fxRateRequired:
                return "这笔外币缺少写入时的汇率快照，不能直接编辑。冲销后按新金额重记即可。"
            case .correctionNotAllowed:
                return "这笔已经删掉或冲销过了，不能再改一次。"
            case .categoryNameTaken(let name):
                return "已经有「\(name)」这个分类了。"
            case .invalidAmount:
                return "金额要大于 0。"
            case .unknownTransaction:
                return "没找到这笔记录（可能已被清空或删掉）。"
            case .transferRequiresDestination:
                return "这笔是转账，但没说是转给谁。可以说「转给妈妈 500」。"
            case .transferSourceEqualsDestination:
                return "转出和转入是同一个账户。取现/存钱要在两类账户之间。"
            case .amountOverflow:
                return "这笔金额超出可处理范围，没有写入。请检查是不是多打了几位。"
            case .concurrentModification:
                // 用户视角：账本在你操作期间变了 → 重试即可，不用理解"版本"这个词。
                return "账本刚刚有新变动，这笔没有写入（避免基于旧数据算错）。再试一次就好。"
            case .invariantViolation(let detail):
                // 提交前不变量被破坏 = 事务已回滚，账本没有被写坏。
                // 文案要给出"没有落账"的确定感，并留一句可复现的线索。
                return "这笔没有记上（系统自检未通过：\(detail)）。账本没有被改动，可以稍后重试。"
            }
        }
        return message(forDescription: String(describing: error))
    }

    /// 只有错误描述（例如批量记账时上游已经拍成了字符串）时的映射。
    public static func message(forDescription text: String) -> String {
        if text.contains("transferRequiresDestination") {
            return "这笔是转账，但没说是转给谁。可以说「转给妈妈 500」。"
        }
        if text.contains("transferSourceEqualsDestination") {
            return "转出和转入是同一个账户。取现/存钱需要在两类账户之间（比如「招商银行」和「现金」）。"
        }
        if text.contains("accountNotFound") {
            return "这个账户不存在了，换一个账户再试。"
        }
        if text.contains("amountMustBePositive") || text.contains("invalidAmount") {
            return "金额要大于 0。"
        }
        if text.contains("concurrentModification") {
            return "账本刚刚有新变动，这笔没有写入（避免基于旧数据算错）。再试一次就好。"
        }
        if text.contains("fxRateUnavailable") {
            return "暂时拿不到汇率（离线时会这样）。连上网再记一次，或先按本币记。"
        }
        if text.contains("idempotencyConflict") {
            return "这句话今天已经记过了（同一笔不会重复入账）。"
        }
        // 兜底也不能把参数括号与枚举名原样甩给用户（那是开发者信息，不是给用户的话）
        let head = text.split(separator: "(").first.map(String.init) ?? text
        return "没能记上（\(head)）。可以重说一次这类话：「咖啡 35」。"
    }
}

// MARK: - 云端 AI 配置状态（界面要说实话）

/// 「云端 AI」开关的真实状态。
///
/// 为什么需要：开关打开但没填 Key 时，网关根本建不起来，App 会**静默退回本地规则**——
/// 用户以为自己开了 AI，其实一行都没走云端。静默降级比明确失败更伤信任，
/// 所以这里把"实际会走哪条路"算出来给界面说实话。
public enum CloudAIStatus: Equatable, Sendable {
    case off
    case enabledButUnconfigured      // 开了但缺 Key/地址/模型 → 实际仍走本地
    case configured(model: String)

    public var headline: String {
        switch self {
        case .off:
            return "默认：本地规则 + 端侧 AI（免费 / 离线 / 私有）。云端仅在低置信度时补充。"
        case .enabledButUnconfigured:
            return "已开启但还没配好（缺 API Key 或地址），当前仍然只走本地规则。"
        case .configured(let model):
            return "已配置（模型 \(model)）。云端不可用时会自动退回本地规则，并如实说明未判读。"
        }
    }

    public var isDegraded: Bool { self == .enabledButUnconfigured }

    public static func resolve(enabled: Bool, hasKey: Bool, baseURL: String, model: String) -> CloudAIStatus {
        guard enabled else { return .off }
        let trimmedModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hasKey, !baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !trimmedModel.isEmpty else {
            return .enabledButUnconfigured
        }
        return .configured(model: trimmedModel)
    }
}

extension RecordErrorCopy {
    /// 把 minor units 显示成两位小数的金额（错误文案里也要给用户能核对的数）。
    static func formatMinor(_ minorUnits: Int64) -> String {
        String(format: "%.2f", Double(minorUnits) / 100)
    }
}
