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
    public let safeToSpend: EstimateDisplay
    public let headline: String?      // AI Brief 第一行（「一切正常」可为 nil 摘要）
    public let ledgerVersion: Int64
    /// 额度被扣减项吃光的解释（结果 ≤0 时 UI 必须说明原因）
    public let explanation: SafeToSpendEngine.Explanation?

    public init(
        monthSpentMinor: Int64, monthIncomeMinor: Int64,
        safeToSpend: EstimateDisplay, headline: String?, ledgerVersion: Int64,
        explanation: SafeToSpendEngine.Explanation? = nil
    ) {
        self.monthSpentMinor = monthSpentMinor
        self.monthIncomeMinor = monthIncomeMinor
        self.safeToSpend = safeToSpend
        self.headline = headline
        self.ledgerVersion = ledgerVersion
        self.explanation = explanation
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

    public func draft(from rawInput: String) async throws -> TransactionDraft {
        let extraction = await agent.extract(rawInput)
        return try await pipeline.draft(fromResolved: extraction, rawInput: rawInput)
    }

    public func confirm(
        _ draft: TransactionDraft,
        rawInput: String,
        source: TransactionSource,
        receiptPath: String? = nil
    ) async throws -> Transaction {
        try await pipeline.confirm(draft, rawInput: rawInput, source: source, receiptPath: receiptPath)
    }

    // MARK: Home（State + Safe-to-Spend）

    public func homeState(
        accounts: [Account],
        transactions: [Transaction],
        ledgerVersion: Int64,
        constitutionMinimumBufferMinor: Int64?
    ) -> HomeState {
        let now = clock.now()
        let period = currentMonthToDateInterval(reference: now, calendar: calendar)
        let currency = accounts.first(where: { $0.isDefault })?.currency ?? accounts.first?.currency ?? .cny
        let flow = CashflowEngine.cashflow(transactions: transactions, period: period, currency: currency)

        // Safe-to-Spend 唯一公式（docs/01 §4）：本月剩余天数 × 日均可用 → 近似档
        let cashLike = accounts
            .filter { $0.type == .cash || $0.type == .bank || $0.type == .eWallet }
            .reduce(0) { $0 + $1.initialBalanceMinor }
        let daysLeft = max(1, (calendar.range(of: .day, in: .month, for: now)?.count ?? 30) - calendar.component(.day, from: now) + 1)
        let pace = Double(flow.expenseMinor) / Double(max(1, period.duration / 86_400))
        let projectedSpend = Int64((pace * Double(daysLeft)).rounded())

        var input = SafeToSpendInput(
            availableCashMinor: cashLike + flow.netMinor,
            minimumCashBufferMinor: constitutionMinimumBufferMinor
        )
        if flow.expenseMinor > 0 {
            input.riskAdjustmentMinor = projectedSpend
        }
        let estimate: HomeState.EstimateDisplay
        switch SafeToSpendEngine.compute(input) {
        case .exact(let v): estimate = .exact(max(0, v))
        case .approximate(let v): estimate = .approximate(max(0, v))
        case .insufficientData: estimate = .unavailable
        }

        return HomeState(
            monthSpentMinor: flow.expenseMinor,
            monthIncomeMinor: flow.incomeMinor,
            safeToSpend: estimate,
            headline: nil, // AI Brief Phase 3b 接入；「一切正常」= nil
            ledgerVersion: ledgerVersion
        )
    }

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
            }
        }
        // 账本层的错误也是**类型化**的：直接按 case 翻，别靠字符串匹配
        // （字符串匹配一旦漏一个分支，用户看到的就是枚举名，例如 idempotencyConflict）。
        if let ledgerError = error as? LedgerError {
            switch ledgerError {
            case .idempotencyConflict:
                return "这句话今天已经记过了（同一笔不会重复入账）。"
            case .accountNotFound:
                return "这个账户不存在了（可能刚被清空）。换一个账户再试，或在「我的」里加一个。"
            case .accountArchived:
                return "这个账户已停用，换一个账户再记。"
            case .currencyMismatchWithAccount(let expected, let actual):
                return "账户是 \(expected.rawValue)，这笔是 \(actual.rawValue)。换成对应币种的账户，或按本币记。"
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
