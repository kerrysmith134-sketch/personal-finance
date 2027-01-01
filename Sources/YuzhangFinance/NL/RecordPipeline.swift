import Foundation
import CryptoKit
import YuzhangDomain
import YuzhangShared

// RecordPipeline：自然语言 → Draft → 确认 → Ledger 的编排器（TransactionService 角色，docs/02 §7）。
// 链路冻结（docs/04 §3）：规则解析 → 确定性 Resolver → Draft → 用户确认 → LedgerPort.record。
// LLM 永不直接写 Ledger；confirm 是唯一入账入口（INV-02/03）。

public enum RecordPipelineError: Error, Equatable, Sendable {
    case missingAmount
    case missingAccount
    case accountHintNotFound(String)
    case missingMerchantResolution
    case fxRateUnavailable(from: CurrencyCode, to: CurrencyCode)
    /// 还没准备好的状态（App 刚启动、账本/管线尚未就绪）。
    ///
    /// 单独一档而不是复用别的错误：对用户来说"稍等一下再记"与
    /// "这句话没听出金额"是**完全不同**的行动指引。
    case notReady
    /// 账本有被隔离的坏数据（重放不完整）。校准会基于错误余额算差额，必须拒绝。
    case ledgerIncomplete(reason: String)
    /// 账**已经记下**，但用户话里带的附加意图（要报销 / 给谁花的）没存上。
    /// 必须让用户知道并重试——重试走幂等键，不会重复记账（审计：写失败不得变成看似正常）。
    case sideWriteFailed(String)
}

/// FX 供给协议（Phase 3 接公开汇率源 + 本地缓存；INV-17：写入时快照汇率，保证可重放）。
public protocol FXProvider: Sendable {
    /// 1 单位 from = ? 单位 to。
    func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal?
}

/// 同币种恒等；跨币种由真实 Provider 提供（测试用固定汇率）。
public struct ConstantFXProvider: FXProvider {
    public init() {}
    public func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal? {
        from == to ? 1 : nil
    }
}

/// 固定汇率表（测试/演示）。
public struct FixedRateFXProvider: FXProvider {
    private let table: [String: Decimal]
    public init(_ table: [String: Decimal]) { self.table = table }
    public func rate(from: CurrencyCode, to: CurrencyCode) async -> Decimal? {
        table["\(from.rawValue)-\(to.rawValue)"]
    }
}

public final class RecordPipeline: Sendable {
    public let ledger: any LedgerPort
    public let merchants: any MerchantDirectory
    public let categories: any CategoryDirectory
    /// 身份标签（可选能力：默认 no-op，见 `BeneficiaryDirectory` 的默认实现）。
    public let beneficiaries: any BeneficiaryDirectory
    /// 学习观察记录（自学习/自进化的进料口；可选能力，默认不记录）。
    public let learning: any LearningObserver
    /// 校准留痕（B-30）。可选能力：不接时校准仍能工作，但"目标余额/前值/差额"不会被记住——
    /// 生产装配必须传（App / Siri 都传 `store`）。
    public let calibrationOperations: (any CalibrationOperationDirectory)?
    /// 账本完整性来源（可选能力）。不接时按"干净"处理——生产装配必须传 `store`。
    public let ledgerIntegrity: (any LedgerIntegrityReporting)?
    public let clock: YuzhangClock
    public let timeZone: TimeZone
    public let parserConfig: NLParserConfig
    public let fx: any FXProvider
    /// 执行闸门：决定"语账能不能不问就把事情做了"。默认 = 冻结档位。
    public let autonomy: AutonomyGate

    public init(
        ledger: any LedgerPort,
        merchants: any MerchantDirectory,
        categories: any CategoryDirectory,
        beneficiaries: any BeneficiaryDirectory = NoBeneficiaryDirectory(),
        learning: any LearningObserver = NoLearningObserver(),
        calibrationOperations: (any CalibrationOperationDirectory)? = nil,
        ledgerIntegrity: (any LedgerIntegrityReporting)? = nil,
        clock: YuzhangClock = SystemClock(),
        timeZone: TimeZone = .current,
        parserConfig: NLParserConfig = .standard,
        fx: any FXProvider = ConstantFXProvider(),
        autonomy: AutonomyGate = AutonomyGate()
    ) {
        self.ledger = ledger
        self.merchants = merchants
        self.categories = categories
        self.beneficiaries = beneficiaries
        self.learning = learning
        self.calibrationOperations = calibrationOperations
        self.ledgerIntegrity = ledgerIntegrity
        self.clock = clock
        self.timeZone = timeZone
        self.parserConfig = parserConfig
        self.fx = fx
        self.autonomy = autonomy
    }

    // MARK: - Draft

    /// 说一句话 → 待确认卡片的数据（Draft ≠ Transaction）。
    /// 学习命中（已记住的商户→分类）在此直接应用。
    ///
    /// **每次解析都带上"学到的词"**：用户刚纠正过的词必须**立刻**对下一句生效
    /// （否则"我改了它却没记住"就是最刺眼的体验缺口）。量级只有几十~几百行，不值得缓存。
    public func draft(from rawInput: String) async throws -> TransactionDraft {
        let learned: [(category: String, keyword: String)]
        do {
            learned = try await merchants.fetchLearnedClassKeywords()
        } catch {
            // 解析不该因此失败，但"学到的词没读出来"必须留痕（否则表现为"它怎么没学会"）。
            YuzhangLog.warning("读取学到的关键词失败（本次按未学习处理）：\(error)")
            learned = []
        }
        let parsed = ChineseRuleParser.parse(rawInput, config: parserConfig.withLearned(learned))
        return try await draft(
            fromResolved: parsed.extraction, rawInput: rawInput,
            matchedLearnedKeyword: parsed.matchedLearnedKeyword
        )
    }

    /// 接受上游（TransactionAgent 已做云端补全）的 Extraction，解析链从这里接管。
    // MARK: - 对账（余额校准）

    /// 校准结果：差额为 0 时是 no-op（已对平），调用方要能区分「记了一笔」和「本来就对」。
    public enum CalibrationOutcome: Equatable, Sendable {
        case recorded(deltaMinor: Int64, direction: EffectDirection, transaction: Transaction)
        case alreadyAccurate(balanceMinor: Int64)
    }

    /// 「支付宝实际余额是 X，系统算的是 Y」——差额用一笔 `adjustment` 记录。
    ///
    /// 方向在这里**算出来**而不是让用户选：用户只声明事实（实际余额），
    /// 加钱还是扣钱是差额的符号，让用户自己挑方向等于把算术推回给人。
    /// 校准**改余额但不进任何收支口径**（统计引擎全部排除 adjustment）——
    /// 否则校准一次、本月支出就虚增一次，账越对越歪。
    public func calibrateBalance(
        accountID: AccountID,
        expectedMinor: Int64,
        note: String? = nil
    ) async throws -> CalibrationOutcome {
        // **0 是合法的余额声明**（"支付宝里没钱了"是事实，不是录入错误）。
        // 只有负数被拒绝：余额可以为负（信用卡欠款），但那属于账户事实，
        // 不该由"对账"这个动作把用户声明的正数改成负数——所以负输入仍是错误。
        guard expectedMinor >= 0 else { throw LedgerError.invalidAmount }
        guard let account = try await ledger.fetchAccount(accountID) else {
            throw LedgerError.accountNotFound(accountID)
        }
        // **重放必须给全部账户**：此前只传 `[account]`，只要用户有第二个账户（或有转账），
        // 其它账户的效应就会让 `replay` 抛 `unknownAccount` —— 校准对多账户用户完全不可用，
        // 而单账户测试正好漏掉了这个场景。
        // **账本不完整时不对账**（B-09/C-41）：残缺余额算出的差额会把错账写进账本。
        // 用"已验证重放"统一门禁（C-45），错误映射成用户能行动的文案。
        let integritySummary = await ledgerIntegrity?.integritySummary() ?? .clean
        let accounts = try await ledger.fetchAccounts()
        // 先记下"我是基于哪个版本读的"：重放后、写入前若有人记账，版本会变，
        // 记账时的前置条件会拒绝这笔校准（B-08/B-26：并发校准不再各自基于旧余额各写一笔）。
        let versionBefore = try await ledger.currentLedgerVersion()
        let events = try await ledger.fetchEvents()
        guard let verified = VerifiedEvents(
            events: events, ledgerVersion: versionBefore, integrity: integritySummary
        ) else {
            throw RecordPipelineError.ledgerIncomplete(
                reason: integritySummary.degradationDescription ?? "账本存在被隔离的数据"
            )
        }
        let state = try FinancialStateEngine.replayVerified(verified, accounts: accounts)
        guard let current = state.balance(of: accountID) else {
            throw LedgerError.accountNotFound(accountID)
        }
        let (delta, deltaOverflow) = expectedMinor.subtractingReportingOverflow(current.minorUnits)
        guard !deltaOverflow else { throw LedgerError.amountOverflow }
        guard delta != 0 else { return .alreadyAccurate(balanceMinor: current.minorUnits) }
        // `magnitude` 对 Int64.min 也是安全的（不会像 `abs()` 那样 trap）。
        let magnitude = delta.magnitude
        guard magnitude <= UInt64(Int64.max) else { throw LedgerError.amountOverflow }

        // 幂等键由**内容**决定：账户 + 目标余额 + 校准前的余额。
        // 此前用秒级时间戳：同一秒重试会撞键（返回旧结果），隔一秒重试会变成两笔。
        // 三项都相同 = 同一次校准的重试；任何一项不同 = 不同的校准。
        let command = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(
                "calibrate-\(accountID.rawValue.uuidString)-\(expectedMinor)-\(current.minorUnits)"
            ),
            type: .adjustment,
            amount: Money(unchecked: Int64(magnitude), currency: account.currency),
            accountID: accountID,
            occurredAt: clock.now(),
            note: note ?? "余额校准：系统 \(MoneyText.format(minor: current.minorUnits)) → 实际 \(MoneyText.format(minor: expectedMinor))",
            source: .manual,
            adjustmentDirection: delta > 0 ? .increase : .decrease,
            expectedLedgerVersion: versionBefore
        )
        let transaction = try await ledger.record(command)
        // **校准留痕**（B-30）：目标余额、校准前余额、实际差额、写入的交易与基于的账本版本。
        // 只拼进 note 文本的话，"当时系统算的是多少"事后无法复核；对账冲突也无从排查。
        if let calibrationOperations {
            do {
                try await calibrationOperations.recordCalibrationOperation(CalibrationOperation(
                    accountID: accountID, expectedMinor: expectedMinor,
                    previousMinor: current.minorUnits, deltaMinor: delta,
                    adjustmentTransactionID: transaction.id,
                    ledgerVersion: versionBefore, createdAt: clock.now()
                ))
            } catch {
                // 账已记下、留痕失败：**明确抛出**让调用方重试。
                // 重试会命中记账幂等（同内容同键）并再次尝试写留痕，最终收敛；
                // 静默吞掉则等于"这笔校准以后查不到依据"。
                YuzhangLog.warning("校准留痕写入失败：\(error)")
                throw error
            }
        }
        return .recorded(deltaMinor: delta, direction: delta > 0 ? .increase : .decrease, transaction: transaction)
    }

    /// 一句话记多笔：「午饭 30，晚饭 55」→ 两笔草稿。
    ///
    /// 语义继承：**句级**信息（日期、显式收入/转账/退款、账户线索）整句解析一次，
    /// 分段里没说的继承整句——分段解析只会丢上下文（"昨天…咖啡 20，蛋糕 18"的
    /// "昨天"只在整句里）。
    /// 幂等防撞：确认键 = SHA(原话|120s桶)。两段**逐字相同**（"咖啡 20，咖啡 20"是真两杯）
    /// 会撞同一个键、被幂等吞掉一笔——所以重复段追加序号后缀，让键天然不同。
    public func draftEntries(from rawInput: String) async throws -> [TransactionDraft] {
        try await draftEntriesReporting(from: rawInput).drafts
    }

    /// 分段解析结果：**没解析出来的片段必须能被调用方报到**（B-01）。
    ///
    /// 修前用 `try?` + `continue` 静默跳过：用户说"午饭 30，打车"，
    /// 界面只出现一笔，另一句既没报错也没提示——用户以为都记下了。
    public struct EntryDraftingResult: Sendable {
        public let drafts: [TransactionDraft]
        /// 解析不出金额/整段失败的原句片段（调用方应当提示用户"这几句没记上"）。
        public let skippedSegments: [String]
        public init(drafts: [TransactionDraft], skippedSegments: [String]) {
            self.drafts = drafts
            self.skippedSegments = skippedSegments
        }
    }

    public func draftEntriesReporting(from rawInput: String) async throws -> EntryDraftingResult {
        let split = ChineseRuleParser.splitIntoEntrySegmentsReporting(rawInput)
        let segments = split.segments
        guard segments.count > 1 else {
            return EntryDraftingResult(drafts: [try await draft(from: rawInput)], skippedSegments: [])
        }
        let whole = try await draft(from: rawInput)

        var drafts: [TransactionDraft] = []
        // 切分阶段就被判定"没有金额"的段也要如实上报
        var skipped: [String] = split.dropped
        var seenSegmentTexts: [String: Int] = [:]
        for segment in segments {
            // 重复段改名：第二个「咖啡 20」→「咖啡 20（第2笔）」，
            // 幂等键随之不同——真两杯就记两笔，幂等只防"同一笔"。
            var segmentText = segment
            if let count = seenSegmentTexts[segment] {
                seenSegmentTexts[segment] = count + 1
                segmentText = "\(segment)（第\(count + 1)笔）"
            } else {
                seenSegmentTexts[segment] = 1
            }
            guard var entry = try? await draft(from: segmentText),
                  entry.resolvedAmount != nil else {
                // 记下"这一句没解析出来"，而不是静默丢掉
                skipped.append(segment)
                continue
            }
            // 句级继承（分段解析拿不到整句上下文）
            if entry.extraction.dateExpression == nil { entry.resolvedDate = whole.resolvedDate }
            if entry.resolvedAccountID == nil { entry.resolvedAccountID = whole.resolvedAccountID }
            if entry.extraction.type == nil, let wholeType = whole.extraction.type, wholeType != .expense {
                entry = TransactionDraft(
                    extraction: entry.extraction, resolvedAmount: entry.resolvedAmount,
                    resolvedDate: entry.resolvedDate, resolvedAccountID: entry.resolvedAccountID,
                    resolvedDestinationAccountID: entry.resolvedDestinationAccountID,
                    resolvedCategoryID: entry.resolvedCategoryID, resolvedMerchantID: entry.resolvedMerchantID,
                    type: wholeType
                )
            }
            drafts.append(entry)
        }
        // 全都读不出金额 → 退回整句，让原有的"缺金额"文案说话
        guard !drafts.isEmpty else {
            return EntryDraftingResult(drafts: [whole], skippedSegments: [])
        }
        return EntryDraftingResult(drafts: drafts, skippedSegments: skipped)
    }

    public func draft(
        fromResolved extraction: TransactionExtraction,
        rawInput: String,
        matchedLearnedKeyword: String? = nil
    ) async throws -> TransactionDraft {
        let extraction = extraction
        let reference = clock.now()

        var draft = TransactionDraft(
            extraction: extraction, type: extraction.type ?? .expense,
            // 分类若是学到的词判的，记下是哪个词——被推翻时才知道该收窄哪条学习
            matchedLearnedKeyword: matchedLearnedKeyword
        )

        // 金额解析：币种未标明 → 默认账户币种（在 resolveAccount 后回填）；已标明 → 原币种
        if let candidate = extraction.amount {
            draft.resolvedAmount = Money(
                minorUnits: candidate.minorUnits,
                currency: candidate.currency ?? parserConfig.defaultCurrency
            )
        }

        // 时间解析（确定性）
        draft.resolvedDate = DateResolver.resolve(
            expression: extraction.dateExpression,
            reference: reference,
            timeZone: timeZone
        ) ?? reference

        // 账户解析：显式线索（模糊包含匹配）> 默认账户
        let accounts = try await ledger.fetchAccounts()
        let resolvedAccount = resolveAccount(hint: extraction.accountHint, accounts: accounts)
        draft.resolvedAccountID = resolvedAccount?.id

        // 转账的"隐含对方"：有些说法本身就是转账、但没说转给谁
        // （「还信用卡 3200」= 把钱挪到信用卡）。此前这类会走到
        // `transferRequiresDestination` 直接记账失败——用户看到的是一个报错，
        // 而他说的这句话意思非常明确。这里补上确定的对方账户。
        if draft.type == .transfer, draft.resolvedDestinationAccountID == nil,
           extraction.destinationHint == nil,
           let spec = Knowledge.transferDestinationSpecs.first(where: { rawInput.contains($0.phrase) }) {
            let existing = accounts.first { MerchantNormalizer.normalize($0.name).contains(MerchantNormalizer.normalize(spec.accountName)) }
            if let existing {
                draft.resolvedDestinationAccountID = existing.id
            } else {
                // **草稿阶段不建账户**（B-03 剩余）：只挂名字，确认时再建。
                draft.pendingDestinationAccountName = spec.accountName
                draft.notes.append("确认后会创建「\(spec.accountName)」账户")
            }
        }

        // 「取现/存钱」的语义是"在现金与非现金账户之间挪"：若对方与来源恰好是同一个账户
        // （例如默认账户就是现金），必须把**来源**换成另一类账户，否则就是"自己转给自己"。
        // 没有另一类账户时不硬造：让账本的校验报错（比悄悄改资金来源更安全）。
        if draft.type == .transfer,
           let destinationID = draft.resolvedDestinationAccountID,
           destinationID == draft.resolvedAccountID {
            let current = accounts.first { $0.id == destinationID }
            if let alternative = accounts.first(where: { $0.id != destinationID && $0.type != current?.type }) {
                draft.resolvedAccountID = alternative.id
            }
        }

        // 转账对方解析（PRD §6.3）：按名字匹配已有账户；无 → 建「外部·X」占位账户
        if draft.type == .transfer, let hint = extraction.destinationHint {
            let normalized = MerchantNormalizer.normalize(hint)
            if let matched = accounts.first(where: { MerchantNormalizer.normalize($0.name).contains(normalized) }) {
                draft.resolvedDestinationAccountID = matched.id
            } else {
                // **草稿阶段不建占位账户**（B-03 剩余）
                draft.pendingDestinationAccountName = "外部·\(hint)"
                draft.notes.append("确认后会创建「外部·\(hint)」账户")
            }
        }
        if let account = resolvedAccount, extraction.amount?.currency == parserConfig.defaultCurrency,
           extraction.amount != nil, !hasExplicitCurrency(rawInput) {
            // 未标明币种 → 跟随账户币种
            draft.resolvedAmount = extraction.amount.flatMap { Money(minorUnits: $0.minorUnits, currency: account.currency) }
        }

        // 金额还是没落地时，如实告诉用户**为什么**没有金额，而不是让他面对一个空框猜。
        // 这里的判据是"用户这句话里根本没出现任何数字"——这是最常见也最容易解释的一种：
        // 用户说了事由、没说多少钱（「星巴克」）。NL 层认不出来、AI 报的数又没有证据，
        // 于是金额留空等用户填。**空着是正确的，但必须解释**。
        if draft.resolvedAmount == nil, InputAmountEvidence.amountsMinor(in: rawInput).isEmpty {
            draft.notes.append("这句话里没有金额，请补一个数——AI 报的数如果不在你的原话里，我们不会替你填。")
        }

        // 分类的"候选"（学习映射 或 内容关键词给出的那个）。**是否代填由自主授权 + 来源决定**：
        // 同模式（与该商户历史记法一致）→ 直接填，不打扰；新建议（与历史不符/无历史）→ 留空待确认。
        // 这样"天天记的同类"不必每笔重问，只有 AI 给的新分类建议才要人点头。
        var candidate: (categoryID: CategoryID, why: String)?
        // 来源（U3）：默认 `.historicalMatch`（= 本机词表/学习映射的确定性回落，
        // 与旧版行为一致，自动填不打扰）。**只有「该商户历史确认过的分类」这条路径**
        // 会经 `suggestionJudgement` 判一次：本次建议与历史名不符（或无历史）→ `.novel`，
        // 那才是"AI/新建议要人点头"。单测测的判据 = 线上跑的判据（此前按分支硬编码，会漂移）。
        var origin: AutonomyGate.SuggestionOrigin = .historicalMatch
        // 商户与分类解析：学习映射 > 内容关键词（extraction.category）> 其他
        if let merchantText = extraction.merchant {
            let normalized = MerchantNormalizer.normalize(merchantText)
            let isPlatform = Knowledge.platformMerchants.contains {
                normalized.contains(MerchantNormalizer.normalize($0))
            }
            if let learned = try await merchants.findMerchant(normalizedName: normalized) {
                draft.resolvedMerchantID = learned.id
                // 平台型商户即使历史上有默认分类也不套用：必须按本次购买内容归类
                // 学到的分类先记成"候选"，**填不填由自主授权闸门决定**（见下方统一判定）。
                if let learnedCategory = learned.defaultCategoryID, !isPlatform {
                    candidate = (learnedCategory, "你上次把它归到这一类")
                    // 判据的"本次建议名"= **学到的那个分类自己**（不是 extraction.category——
                    // 那是词表给的另一条线索，本分支压根没采用它）。历史名 = 同一分类的名字。
                    // 所以学习映射命中时永远是 .historicalMatch（自动填、不打扰）；
                    // 这条判据的意义在于：若历史分类名取不到（查表失败），宁可判 novel 先过目，
                    // 也不在"不确定这就是上次那个分类"时默默替用户填错。
                    let learnedName = await categoryName(of: learnedCategory)
                    origin = Self.origin(for: Self.suggestionJudgement(
                        proposedCategoryName: learnedName,
                        historicalCategoryName: learnedName
                    ))
                }
            }
        }
        if candidate == nil, let hint = extraction.category {
            if let category = try await categories.findCategory(named: hint) {
                // 内容关键词 = **本机词表的确定性回落**，与旧版行为一致：它不"与历史矛盾"，
                // 是词表本身判出来的，故按同模式自动填（不打扰）。
                // 真正的"新建议"（AI 云端第二意见）在 App 层按同一 suggestionJudgement 口径
                // 覆写成 pendingAIRecommendation——那条路径才要人点头。
                candidate = (category.id, "按这句话的内容像是这一类")
            } else if hint != Knowledge.fallbackCategory {
                // **草稿阶段不建分类**（B-03）：只记名称，确认时才创建。
                // 用户丢弃草稿 → 分类表里不该多出一个再也不会用的"分类"。
                draft.pendingCategoryName = hint
                draft.notes.append("确认后会新建分类「\(hint)」")
            }
        }

        // **把 AI 的语义判断讲出来**：为什么归到这一类；以及"这个分类是它新建的"。
        // 用户会质疑分类（"为什么给儿子买书算教育？"）——一句依据比一个分类名有用得多；
        // 而"AI 替你新建了分类"是用户必须知道的事，否则他会以为是系统内置的。
        if let reason = extraction.categoryReason, !reason.isEmpty {
            let name = extraction.category ?? ""
            if extraction.categoryIsNew, !name.isEmpty {
                draft.notes.append("AI 新建了分类「\(name)」：\(reason)。不对就改，改完会记住。")
            } else if !name.isEmpty {
                draft.notes.append("归到「\(name)」：\(reason)")
            }
        }
        // 来源感知闸门：同模式（该商户历史确认过的分类）直接填；新建议 → 先留空待确认。
        // `origin` 由上面的 `suggestionJudgement`（名字相等判据）经 `origin(for:)` 映射而来，
        // **单测测的规则 = 线上跑的规则**——此前这里按分支硬编码，与被测函数漂移（测试给假信心）。
        // 档位上限仍然生效：用户把「自动分类」调低后，同模式也不再自动填。
        if draft.resolvedCategoryID == nil, let candidate {
            if autonomy.mayAutoCategorize(.categorization, origin: origin) {
                draft.resolvedCategoryID = candidate.categoryID
            } else {
                draft.pendingAIRecommendation = candidate.categoryID
                let reason = autonomy.reasonForAsking(.categorization, origin: origin) ?? "需要你过目"
                draft.notes.append("\(reason)：\(candidate.why)，确认后自动记住。")
            }
        }

        // 兜底分类**只给支出**。
        //   · 转账没有"花在什么上"的概念——塞「其他」会让列表把它显示成「其他」而不是「转账」，
        //     也会污染分类选择器（压力测试扫出来的）。
        //   · **退款同样不该有**：它是"把钱拿回来"，不是一类消费。
        //     尤其**报销到账**：它冲抵的是**原来那笔支出**的分类，自己不该另立一个消费分类
        //     （早先会被套上「报销」这个**收入**分类，正是本轮修掉的错误口径）。
        if draft.resolvedCategoryID == nil, draft.type == .expense {
            let fallback = try await categories.ensureCategory(named: Knowledge.fallbackCategory)
            draft.resolvedCategoryID = fallback.id
        }
        if draft.resolvedMerchantID == nil, let merchantText = extraction.merchant {
            // **草稿阶段不建商户**（B-03）：此前这句注释写着"确认时创建"，代码却在草稿期就建了。
            // 现在只把名字挂在草稿上，confirm 时才真正 upsert。
            draft.pendingMerchantName = merchantText
        }

        return draft
    }

    // MARK: - Confirm（唯一入账入口）

    /// 用户右滑确认。幂等键 = 原始输入 + 参考日期（同输入同日重复确认只入一笔）。
    @discardableResult
    public func confirm(
        _ draft: TransactionDraft,
        rawInput: String,
        source: TransactionSource,
        receiptPath: String? = nil,
        skipAutoBeneficiary: Bool = false
    ) async throws -> Transaction {
        guard let amount = draft.resolvedAmount else { throw RecordPipelineError.missingAmount }
        guard let accountID = draft.resolvedAccountID else { throw RecordPipelineError.missingAccount }

        // 多币种折算（写入时快照汇率，PRD §8.3 + docs/02 §2）：原币种保留在 amount，效应按账户币种。
        let accounts = try await ledger.fetchAccounts()
        guard let account = accounts.first(where: { $0.id == accountID }) else {
            throw LedgerError.accountNotFound(accountID)
        }
        let effect = try await Self.resolveEffect(
            amount: amount, accountCurrency: account.currency, fx: fx
        )
        let effectAmount = effect.amount

        // **确认时才创建草稿期挂起的对方账户**（B-03 剩余）。
        // 用 `.eWallet` 作为占位类型；与草稿期创建时的语义一致。
        var resolvedDestinationAccountID = draft.resolvedDestinationAccountID
        if resolvedDestinationAccountID == nil, let name = draft.pendingDestinationAccountName {
            let created = try await ledger.ensureAccount(
                name: name, type: .eWallet, currency: account.currency
            )
            resolvedDestinationAccountID = created.id
        }
        // "自己转给自己"的兜底也必须在这里做（草稿期拿不到新建账户的 ID）
        var effectiveAccountID = accountID
        if draft.type == .transfer, let destinationID = resolvedDestinationAccountID,
           destinationID == accountID {
            if let alternative = accounts.first(where: { $0.id != destinationID && $0.type != account.type }) {
                effectiveAccountID = alternative.id
            }
        }

        // **确认时才创建草稿期挂起的商户/分类**（B-03）。
        var resolvedMerchantID = draft.resolvedMerchantID
        if resolvedMerchantID == nil, let name = draft.pendingMerchantName {
            resolvedMerchantID = try await merchants.upsertMerchant(name: name, categoryID: nil).id
        }
        var resolvedCategoryID = draft.resolvedCategoryID
        if resolvedCategoryID == nil, let name = draft.pendingCategoryName {
            resolvedCategoryID = try await categories.ensureCategory(named: name).id
        }

        let occurredAt = draft.resolvedDate ?? clock.now()
        // **幂等键绑定最终内容**（B-02）：改了金额再确认不会被当成"重复"吞掉。
        let contentKey = Self.idempotencyKey(
            rawInput: rawInput, reference: clock.now(),
            type: draft.type, amount: amount,
            accountID: effectiveAccountID, destinationAccountID: resolvedDestinationAccountID,
            occurredAt: occurredAt,
            merchantID: resolvedMerchantID, categoryID: resolvedCategoryID,
            note: draft.extraction.note
        )
        let command = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(contentKey),
            type: draft.type,
            amount: amount,
            effectAmount: effectAmount,
            fxRate: effect.rate,
            accountID: effectiveAccountID,
            destinationAccountID: resolvedDestinationAccountID,
            occurredAt: occurredAt,
            merchantID: resolvedMerchantID,
            categoryID: resolvedCategoryID,
            note: draft.extraction.note,
            // 原始输入落库：这是"事后能追溯、能修正"的前提
            rawInput: rawInput.isEmpty ? nil : rawInput,
            receiptPath: receiptPath,
            source: source
        )
        // **冲销后重记同一句话**：幂等键由内容决定，冲销不会改变内容 → 重记会撞上
        // 那条已作废的记录。store 层如实拒绝（不能把作废行当本次成功返回），
        // 这里用**确定性后缀键**重试一次：第一次重记新建一笔，之后的相同重试命中的
        // 是那一笔（幂等仍成立），既不让用户看到莫名其妙的失败，也不重复记账。
        let transaction: Transaction
        do {
            transaction = try await ledger.record(command)
        } catch LedgerError.idempotencyHitVoidedRecord {
            let replay = LedgerRecordCommand(
                idempotencyKey: IdempotencyKey(contentKey + "|after-void"),
                type: command.type,
                amount: command.amount,
                effectAmount: command.effectAmount,
                fxRate: command.fxRate,
                accountID: command.accountID,
                destinationAccountID: command.destinationAccountID,
                occurredAt: command.occurredAt,
                merchantID: command.merchantID,
                categoryID: command.categoryID,
                note: command.note,
                rawInput: command.rawInput,
                receiptPath: command.receiptPath,
                source: command.source,
                adjustmentDirection: command.adjustmentDirection
            )
            transaction = try await ledger.record(replay)
        }

        // 学习闭环（L1）：确认即学习 merchant→category（显式确认是最高价值信号，docs/01 §6）
        // 两类例外（否则会学出错误默认分类）：
        //   1) 收入/退款没有支出分类，学进去会把「工资」记成「其他」
        //   2) 平台型商户（京东/淘宝…）商品跨度极大，商户级默认分类会污染后续所有交易
        //      —— 它们只能按购买内容归类（「京东买键盘」→数码，「京东买书」→教育）
        if resolvedMerchantID != nil, let categoryID = resolvedCategoryID,
           Self.isLearnableMerchant(draft: draft, type: command.type) {
            do {
                _ = try await merchants.upsertMerchant(
                    name: draft.extraction.merchant ?? "",
                    categoryID: categoryID
                )
            } catch {
                YuzhangLog.warning("商户→分类学习写入失败（账已记，学习未更新）：\(error)")
            }
            // **关键词级学习**（跨商户泛化）：商户级只覆盖同一个商户字符串，
            // 而真实痛点是同类不同商户——「共享单车」学到交通后，「哈啰单车」也该认。
            // 分类名从 id 反查（解析器只认名字，与内置词典同构）。
            await memorizeClassKeywords(
                merchantText: draft.extraction.merchant ?? "",
                categoryID: categoryID
            )
        }

        // **可报销标记**（"买了显示器要报销，先记下来免得忘"）。
        // 只有支出、且这句话带**未来语气**（要/需/待/记得报销…）才标；
        // 「报销到账」是钱回来，走下面的冲抵路径，**不能**被标成"要报销"。
        var result = transaction
        if command.type == .expense, ReimbursementContext.isReimbursable(rawInput) {
            // 用户的意图（"要报销"）不能静默丢：写失败 → 抛 sideWriteFailed，App 提示重试（幂等，不会重复记账）。
            do {
                try await ledger.setReimbursement(transactionID: transaction.id, status: .pending)
            } catch {
                throw RecordPipelineError.sideWriteFailed("「要报销」标记没存上：\(error)")
            }
            // 重新读回：状态是**后置更新**的，直接把原对象返回会让调用方看到旧值
            // （测试实测踩到：`confirm(...)` 返回的交易 reimbursement 还是 notApplicable）
            if let refreshed = try? await ledger.fetchTransaction(transaction.id) {   // 读不回就返回已知对象（写已成功）
                result = refreshed
            }
        }

        // **身份标签**（"这笔钱是给我儿子花的"）。
        // 加性模型：认不出来就**不打标签**（= 未归属），这是正常状态，不提示、不阻塞。
        // 只对支出认：收入/转账没有"为谁花的"概念。
        // 草稿上已经带好的归属优先（重复计划生成时从计划继承；
        // 用户在确认卡上手动选的也走这里）。**先于**"从话里认"——
        // 自动生成的账没有可认的原话，但它有明确的计划归属。
        if command.type == .expense, !skipAutoBeneficiary, let presetTagID = draft.beneficiaryTagID {
            do {
                try await beneficiaries.setBeneficiary(transactionID: transaction.id, tagID: presetTagID)
            } catch {
                throw RecordPipelineError.sideWriteFailed("「这笔是为谁花的」归属没存上：\(error)")
            }
            if let refreshed = try? await ledger.fetchTransaction(transaction.id) {   // 读不回就返回已知对象（写已成功）
                result = refreshed
            }
        } else if command.type == .expense, !skipAutoBeneficiary {
            do {
                if let tagID = try await resolveBeneficiaryTag(rawInput) {
                    try await beneficiaries.setBeneficiary(transactionID: transaction.id, tagID: tagID)
                    if let refreshed = try? await ledger.fetchTransaction(transaction.id) {   // 读不回就返回已知对象（写已成功）
                        result = refreshed
                    }
                }
            } catch {
                throw RecordPipelineError.sideWriteFailed("「这笔是为谁花的」归属没存上：\(error)")
            }
            if let refreshed = try? await ledger.fetchTransaction(transaction.id) {   // 读不回就返回已知对象（写已成功）
                result = refreshed
            }
        }

        // **报销冲抵**（用户场景："买的东西可报销，报销下来了就应该冲抵"）。
        // 判据是"这句话在说到账"（`ReimbursementEngine.isReimbursementArrival`），
        // 而不是"含报销两个字"——「买显示器 2000 要报销」是**垫钱**，不是到账，不能当成冲抵。
        if command.type == .refund, ReimbursementEngine.isReimbursementArrival(rawInput)
           || (command.type == .refund && ReimbursementContext.mentions(rawInput)) {
            await offsetReimbursement(refund: transaction, rawInput: rawInput)
        }

        // **记录学习观察**（自学习/自进化的进料口）。
        // 这是"AI 猜了什么 / 用户改成了什么"的对比——整条学习链里最贵的监督信号。
        // 一律 `try?`：观察是旁路，丢一条最多学得慢，绝不能让记账失败（INV-18）。
        // 用户改成了哪一类：查一次名字（同时覆盖"AI 猜对了"与"用户改成了别的"两种情况）
        var confirmedCategoryName = draft.extraction.category
        if let categoryID = command.categoryID {
            do {
                if let record = try await categories.fetchCategories().first(where: { $0.id == categoryID }) {
                    confirmedCategoryName = record.name
                }
            } catch {
                YuzhangLog.warning("读取分类名失败（本次纠正观察缺分类名）：\(error)")
            }
        }
        let observation = CorrectionSensor.observe(
            predicted: draft.extraction,
            confirmed: CorrectionSensor.ConfirmedValues(
                amountMinor: transaction.amount.minorUnits,
                categoryName: confirmedCategoryName,
                merchantName: draft.extraction.merchant,
                type: command.type,
                // 金额：判据是"**最终这个数在你的原话里找得到**吗"。
                //
                // 找得到 = 抄你说的事实，没有可学的；找不到 = 有一次值得学的纠正
                // （可能是模型猜的，也可能是你在确认卡上改掉了打错的数）。
                //
                // 注意判据要落在**最终值**而不是"原话里有没有数字"：
                // 说「瑞幸 15」再改成 51，原话里确实有数字，但改后的 51 不在原话里——
                // 那是真实发生的纠正，漏掉它会让"金额总被改"这类规律永远挖不出来（实测踩到）。
                aiProposedAmount: !InputAmountEvidence.admits(
                    minor: transaction.amount.minorUnits, in: rawInput
                ),
                aiProposedCategory: draft.extraction.category != nil,
                aiProposedMerchant: draft.extraction.merchant != nil,
                aiProposedType: draft.extraction.type != nil,
                // 这条分类是不是"学到的词"判的——决定它被推翻时该收窄哪条学习
                learnedKeyword: draft.matchedLearnedKeyword,
                // 确认卡上展示给用户的预测（auto-adopt / 采纳后会换成 AI 分类）——
                // 学习 before 必须取它，否则"AI 改判后用户同意"被记成一次纠正。
                displayedCategoryName: draft.presentedCategoryName
            ),
            occurredAt: clock.now(),
            modality: CorrectionSensor.modality(for: source),
            subject: .transaction(transaction.id.rawValue)
        )
        do {
            try await learning.recordLearningEvent(observation)
        } catch {
            YuzhangLog.warning("纠正观察写入学习事件失败（这次纠正没进入学习）：\(error)")
        }
        return result
    }

    /// 从话里解析出身份标签的 ID（已有就用，没有就按名建）。
    ///
    /// **为什么"按名建"是安全的**：用户说的是「给儿子买书」——"儿子"是他自己讲出来的词，
    /// 不是系统猜的。加上标签是可选的（建错了不用、不影响任何总额），代价很低。
    /// 而如果这里不建，用户就得先去「我的」里手建一个标签，识别才有用——那太绕。
    /// 从话里认"这笔是为谁花的"。读/写失败都**抛**：这是用户的意图，不能静默变成"未归属"
    /// （与学习旁路不同——旁路丢了只是学得慢，INV-18；归属丢了是用户要的事实没记上）。
    private func resolveBeneficiaryTag(_ rawInput: String) async throws -> BeneficiaryTagID? {
        // 没有身份词的句子不读清单：目录坏掉也不能让一句"午饭 35"记不了账。
        guard BeneficiaryMatcher.mayMentionBeneficiary(in: rawInput) else { return nil }
        let existing = try await beneficiaries.fetchBeneficiaryTags()
        let matched = BeneficiaryMatcher.match(text: rawInput, tags: existing)
        if let tag = matched.tag { return tag.id }
        guard let candidate = matched.candidateName else { return nil }
        return try await beneficiaries.ensureBeneficiaryTag(named: candidate).id
    }

    /// 把一笔"报销到账"挂到它最可能冲抵的那笔待报销支出上。
    ///
    /// 匹配与写入都在存储层一处完成（`linkReimbursement`），这里只负责判断"这句话是不是报销到账"。
    /// 失败不影响记账：退款本身已经记下了，支出也已经被冲减
    /// （`CashflowEngine` 里 `expense -= refund`），关联只是**追溯信息**，所以 `try?` 是有意的。
    private func offsetReimbursement(refund: Transaction, rawInput: String) async {
        // 关联只是追溯信息，失败不记账失败——但要留痕（此前 try? 静默）。
        do {
            _ = try await ledger.linkReimbursement(
            refundTransactionID: refund.id,
            amountMinor: refund.amount.minorUnits,
            currency: refund.amount.currency,
            // 这句话里"说的是什么东西"——找那笔垫款的主要线索
            subjectKeywords: ReimbursementContext.subjectKeywords(in: rawInput),
            reason: "报销到账（\(rawInput.prefix(24))）冲抵"
        )
        } catch {
            YuzhangLog.warning("报销到账关联垫款失败（追溯信息缺失，金额已正确冲减）：\(error)")
        }
    }

    /// 把这次确认的「商户 → 分类」泛化成若干「词 → 分类」条目。
    ///
    /// 失败不影响记账（学习是尽力而为的旁路，`try?` 是有意的）——
    /// 但**不能**吞掉记账本身的错误，那条路径上面已经用 `try` 严格处理。
    ///
    /// 分类名靠 `fetchCategories` 反查：解析器只认**名字**（与内置词典同构），
    /// 所以这里必须把 id 换回 name。全量取（几十行）远比加一个 `findCategory(id:)` 端口面小。
    private func memorizeClassKeywords(merchantText: String, categoryID: CategoryID) async {
        guard let name = await categoryName(of: categoryID) else { return }
        let candidates = LearnedKeywordExtractor.candidates(from: merchantText)
        guard !candidates.isEmpty else { return }
        for keyword in candidates {
            do {
                try await merchants.memorizeClass(
                    keyword: keyword, categoryName: name, sourceMerchant: merchantText
                )
            } catch {
                YuzhangLog.warning("关键词「\(keyword)」学习写入失败：\(error)")
            }
        }
    }

    /// id → name（`fetchCategories` 反查，失败安全：宁可判 novel 也不编造历史分类名）。
    private func categoryName(of id: CategoryID) async -> String? {
        do {
            return try await categories.fetchCategories().first { $0.id == id }?.name
        } catch {
            YuzhangLog.warning("读取分类名失败（本次跳过关键词学习）：\(error)")
            return nil
        }
    }

    /// 该商户/该笔交易是否适合沉淀为「商户 → 分类」默认映射。
    static func isLearnableMerchant(draft: TransactionDraft, type: TransactionType) -> Bool {
        guard type == .expense else { return false }
        guard let merchant = draft.extraction.merchant else { return false }
        let normalized = MerchantNormalizer.normalize(merchant)
        return !Knowledge.platformMerchants.contains { normalized.contains(MerchantNormalizer.normalize($0)) }
    }

    // MARK: - Helpers

    /// 跨币种效应折算（写入时汇率快照；同币种返回 nil 表示无需 effectAmount）。
    /// minor×rate 直接得到目标币种 minor；rate 语义 = "1 源币种 minor → N 目标币种 minor"。
    /// 源金额已按 `CurrencyCode.minorUnitScale` 换算（C-35，与 CSV 导入同口径）。
    public static func resolveEffectAmount(
        amount: Money, accountCurrency: CurrencyCode, fx: FXProvider
    ) async throws -> Money? {
        try await resolveEffect(amount: amount, accountCurrency: accountCurrency, fx: fx).amount
    }

    /// 折算并**返回所用汇率**（汇率要随账留存，见 `LedgerRecordCommand.fxRate`）。
    public static func resolveEffect(
        amount: Money, accountCurrency: CurrencyCode, fx: FXProvider
    ) async throws -> (amount: Money?, rate: Decimal?) {
        guard amount.currency != accountCurrency else { return (nil, nil) }
        guard let rate = await fx.rate(from: amount.currency, to: accountCurrency), rate > 0 else {
            // 0 或负汇率不是"汇率"，是坏数据；当成 1 或直接相乘都会写出错账。
            throw RecordPipelineError.fxRateUnavailable(from: amount.currency, to: accountCurrency)
        }
        // 折算口径走 **Domain 的唯一实现**（编辑路径 `LedgerStore.amend` 也用同一份——
        // 同一口径两份实现会跑偏是本项目的既有教训）。
        // 它同时承担"超出 Int64 拒绝而非 trap"与"折算后为 0 拒绝"（0 效应会让余额与流水对不上）。
        guard let minor = FXConversion.effectMinor(
            amountMinor: amount.minorUnits, rate: rate,
            from: amount.currency, to: accountCurrency
        ) else {
            throw RecordPipelineError.fxRateUnavailable(from: amount.currency, to: accountCurrency)
        }
        return (Money(minorUnits: minor, currency: accountCurrency), rate)
    }

    private func resolveAccount(hint: String?, accounts: [Account]) -> Account? {
        guard !accounts.isEmpty else { return nil }
        if let hint {
            let normalized = MerchantNormalizer.normalize(hint)
            if let matched = accounts.first(where: { MerchantNormalizer.normalize($0.name).contains(normalized) }) {
                return matched
            }
            // 找不到线索账户 → 回落默认账户（不阻塞记账，INV-18）
        }
        return accounts.first { $0.isDefault } ?? accounts.first
    }

    private func hasExplicitCurrency(_ rawInput: String) -> Bool {
        let lower = rawInput.lowercased()
        if lower.contains("¥") || lower.contains("￥") || lower.contains("$") || lower.contains("＄") { return true }
        return Knowledge.currencyWords.contains(where: { rawInput.contains($0.suffix) })
    }

    /// 幂等窗口（秒）：同一句话在这个时间窗内重复提交 = **同一次提交**（误触/双击）。
    ///
    /// 为什么不能是"一整天"：一天里"真的又买了一次"极其常见（两杯咖啡、两趟打车、
    /// 两次地铁），用整天做粒度会把合法的第二笔判成重复而**记不上**——记账 App 里
    /// "同一句话在一天内出现两次"是常态，不是异常。
    /// 120 秒足够覆盖手指抖两下，又远小于"人再次买同一件东西"的间隔。
    public static let idempotencyWindow: TimeInterval = 120

    public static func idempotencyKey(rawInput: String, reference: Date) -> String {
        let bucket = Int(reference.timeIntervalSince1970 / idempotencyWindow)
        let payload = "\(rawInput.trimmingCharacters(in: .whitespacesAndNewlines))|\(bucket)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return "nl:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// **按最终内容**生成确认键（B-02）。
    ///
    /// 修前只用"原话 + 120s 时间桶"：用户在确认卡上把 35 改成 50 再确认，
    /// 键没变 → 命中幂等 → 返回**旧交易**，改动被静默吞掉。
    /// 现在把金额/类型/账户/对方账户/时间/商户/分类/备注都纳入键：
    ///   · 内容相同 = 同一次确认的重试 → 幂等命中；
    ///   · 内容变了 = 用户真的改了这笔 → 新键，正常入账。
    public static func idempotencyKey(
        rawInput: String, reference: Date,
        type: TransactionType, amount: Money,
        accountID: AccountID, destinationAccountID: AccountID?, occurredAt: Date,
        merchantID: MerchantID?, categoryID: CategoryID?, note: String?
    ) -> String {
        let bucket = Int(reference.timeIntervalSince1970 / idempotencyWindow)
        // 时间用**天粒度**：用户手抖两秒内重复提交时，`occurredAt` 会差几秒，
        // 若按秒入键就挡不住重复；而用户真的把日期改成另一天时，键应当不同。
        let occurredDay = Int64((occurredAt.timeIntervalSince1970 / 86_400).rounded(.down))
        var parts: [String] = []
        parts.append(rawInput.trimmingCharacters(in: .whitespacesAndNewlines))
        parts.append(String(bucket))
        parts.append(type.rawValue)
        parts.append(String(amount.minorUnits))
        parts.append(amount.currency.rawValue)
        parts.append(accountID.rawValue.uuidString)
        parts.append(destinationAccountID?.rawValue.uuidString ?? "-")
        parts.append(String(occurredDay))
        parts.append(merchantID?.rawValue.uuidString ?? "-")
        parts.append(categoryID?.rawValue.uuidString ?? "-")
        parts.append(note ?? "-")
        let fields = parts
        let digest = SHA256.hash(data: Data(fields.joined(separator: "|").utf8))
        return "nl:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - U1 来源判定（建议分类 vs 该商户历史分类）

    /// 判定结果：这次分类建议是「同模式」还是「新建议」。
    public enum SuggestionJudgement: Sendable, Equatable {
        case historicalMatch
        case novel
    }

    /// 确定性判据：建议分类名 == 该商户历史分类名 → 同模式；否则（含任一缺失/为空）→ 新建议。
    ///
    /// 空串按"缺失"处理：空字符串既不代表一个真实分类，也不该被当成"与历史一致"。
    /// 不引入任何概率阈值——这是布尔相等，符合「不让概率值进入权限判断」。
    public static func suggestionJudgement(
        proposedCategoryName: String?,
        historicalCategoryName: String?
    ) -> SuggestionJudgement {
        guard let proposed = proposedCategoryName, !proposed.isEmpty,
              let historical = historicalCategoryName, !historical.isEmpty else {
            return .novel
        }
        return proposed == historical ? .historicalMatch : .novel
    }

    /// 判定结果 → 闸门可识别的来源枚举。
    static func origin(for judgement: SuggestionJudgement) -> AutonomyGate.SuggestionOrigin {
        switch judgement {
        case .historicalMatch: return .historicalMatch
        case .novel: return .novel
        }
    }
}
