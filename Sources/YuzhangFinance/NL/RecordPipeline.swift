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
    public let clock: YuzhangClock
    public let timeZone: TimeZone
    public let parserConfig: NLParserConfig
    public let fx: any FXProvider

    public init(
        ledger: any LedgerPort,
        merchants: any MerchantDirectory,
        categories: any CategoryDirectory,
        clock: YuzhangClock = SystemClock(),
        timeZone: TimeZone = .current,
        parserConfig: NLParserConfig = .standard,
        fx: any FXProvider = ConstantFXProvider()
    ) {
        self.ledger = ledger
        self.merchants = merchants
        self.categories = categories
        self.clock = clock
        self.timeZone = timeZone
        self.parserConfig = parserConfig
        self.fx = fx
    }

    // MARK: - Draft

    /// 说一句话 → 待确认卡片的数据（Draft ≠ Transaction）。
    /// 学习命中（已记住的商户→分类）在此直接应用。
    public func draft(from rawInput: String) async throws -> TransactionDraft {
        let parsed = ChineseRuleParser.parse(rawInput, config: parserConfig)
        return try await draft(fromResolved: parsed.extraction, rawInput: rawInput)
    }

    /// 接受上游（TransactionAgent 已做云端补全）的 Extraction，解析链从这里接管。
    public func draft(fromResolved extraction: TransactionExtraction, rawInput: String) async throws -> TransactionDraft {
        var extraction = extraction
        let reference = clock.now()

        var draft = TransactionDraft(extraction: extraction, type: extraction.type ?? .expense)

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

        // 转账对方解析（PRD §6.3）：按名字匹配已有账户；无 → 建「外部·X」占位账户
        if draft.type == .transfer, let hint = extraction.destinationHint {
            let normalized = MerchantNormalizer.normalize(hint)
            if let matched = accounts.first(where: { MerchantNormalizer.normalize($0.name).contains(normalized) }) {
                draft.resolvedDestinationAccountID = matched.id
            } else {
                let placeholder = try await ledger.ensureAccount(
                    name: "外部·\(hint)", type: .eWallet,
                    currency: resolvedAccount?.currency ?? parserConfig.defaultCurrency
                )
                draft.resolvedDestinationAccountID = placeholder.id
            }
        }
        if let account = resolvedAccount, extraction.amount?.currency == parserConfig.defaultCurrency,
           extraction.amount != nil, !hasExplicitCurrency(rawInput) {
            // 未标明币种 → 跟随账户币种
            draft.resolvedAmount = extraction.amount.flatMap { Money(minorUnits: $0.minorUnits, currency: account.currency) }
        }

        // 商户与分类解析：学习映射 > 内容关键词（extraction.category）> 其他
        if let merchantText = extraction.merchant {
            let normalized = MerchantNormalizer.normalize(merchantText)
            let isPlatform = Knowledge.platformMerchants.contains {
                normalized.contains(MerchantNormalizer.normalize($0))
            }
            if let learned = try await merchants.findMerchant(normalizedName: normalized) {
                draft.resolvedMerchantID = learned.id
                // 平台型商户即使历史上有默认分类也不套用：必须按本次购买内容归类
                if let learnedCategory = learned.defaultCategoryID, !isPlatform {
                    draft.resolvedCategoryID = learnedCategory
                }
            }
        }
        if draft.resolvedCategoryID == nil, let hint = extraction.category {
            if let category = try await categories.findCategory(named: hint) {
                draft.resolvedCategoryID = category.id
            } else if hint != Knowledge.fallbackCategory {
                let created = try await categories.ensureCategory(named: hint)
                draft.resolvedCategoryID = created.id
            }
        }
        if draft.resolvedCategoryID == nil {
            let fallback = try await categories.ensureCategory(named: Knowledge.fallbackCategory)
            draft.resolvedCategoryID = fallback.id
        }
        if draft.resolvedMerchantID == nil, let merchantText = extraction.merchant {
            // 新商户：确认时创建（学习发生在 confirm 之后）
            let created = try await merchants.upsertMerchant(name: merchantText, categoryID: nil)
            draft.resolvedMerchantID = created.id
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
        receiptPath: String? = nil
    ) async throws -> Transaction {
        guard let amount = draft.resolvedAmount else { throw RecordPipelineError.missingAmount }
        guard let accountID = draft.resolvedAccountID else { throw RecordPipelineError.missingAccount }

        // 多币种折算（写入时快照汇率，PRD §8.3 + docs/02 §2）：原币种保留在 amount，效应按账户币种。
        let accounts = try await ledger.fetchAccounts()
        guard let account = accounts.first(where: { $0.id == accountID }) else {
            throw LedgerError.accountNotFound(accountID)
        }
        let effectAmount = try await Self.resolveEffectAmount(
            amount: amount, accountCurrency: account.currency, fx: fx
        )

        let command = LedgerRecordCommand(
            idempotencyKey: IdempotencyKey(Self.idempotencyKey(rawInput: rawInput, reference: clock.now())),
            type: draft.type,
            amount: amount,
            effectAmount: effectAmount,
            accountID: accountID,
            destinationAccountID: draft.resolvedDestinationAccountID,
            occurredAt: draft.resolvedDate ?? clock.now(),
            merchantID: draft.resolvedMerchantID,
            categoryID: draft.resolvedCategoryID,
            note: draft.extraction.note,
            // 原始输入落库：这是"事后能追溯、能修正"的前提
            rawInput: rawInput.isEmpty ? nil : rawInput,
            receiptPath: receiptPath,
            source: source
        )
        let transaction = try await ledger.record(command)

        // 学习闭环（L1）：确认即学习 merchant→category（显式确认是最高价值信号，docs/01 §6）
        // 两类例外（否则会学出错误默认分类）：
        //   1) 收入/退款没有支出分类，学进去会把「工资」记成「其他」
        //   2) 平台型商户（京东/淘宝…）商品跨度极大，商户级默认分类会污染后续所有交易
        //      —— 它们只能按购买内容归类（「京东买键盘」→数码，「京东买书」→教育）
        if draft.resolvedMerchantID != nil, let categoryID = draft.resolvedCategoryID,
           Self.isLearnableMerchant(draft: draft, type: command.type) {
            _ = try? await merchants.upsertMerchant(
                name: draft.extraction.merchant ?? "",
                categoryID: categoryID
            )
        }
        return transaction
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
    /// minor×rate 直接得到目标币种 minor（统一 ×100 缩放；JPY 等零小数币种 v1 同样按 ×100 存储并文档化）。
    public static func resolveEffectAmount(
        amount: Money, accountCurrency: CurrencyCode, fx: FXProvider
    ) async throws -> Money? {
        guard amount.currency != accountCurrency else { return nil }
        guard let rate = await fx.rate(from: amount.currency, to: accountCurrency) else {
            throw RecordPipelineError.fxRateUnavailable(from: amount.currency, to: accountCurrency)
        }
        var converted = Decimal(amount.minorUnits) * rate
        // 天价汇率/巨额金额防护：超出 Int64 拒绝而非 trap（TDD 战役三 R5）
        guard converted <= Decimal(Int64.max), converted >= 0 else {
            throw RecordPipelineError.fxRateUnavailable(from: amount.currency, to: accountCurrency)
        }
        converted = NSDecimalNumber(decimal: converted).rounding(accordingToBehavior:
            NSDecimalNumberHandler(roundingMode: .plain, scale: 0, raiseOnExactness: false, raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false)).decimalValue
        return try Money(minorUnits: NSDecimalNumber(decimal: converted).int64Value, currency: accountCurrency)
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

    static func idempotencyKey(rawInput: String, reference: Date) -> String {
        let day = Int(reference.timeIntervalSince1970 / 86_400)
        let payload = "\(rawInput.trimmingCharacters(in: .whitespacesAndNewlines))|\(day)"
        let digest = SHA256.hash(data: Data(payload.utf8))
        return "nl:" + digest.map { String(format: "%02x", $0) }.joined()
    }
}
