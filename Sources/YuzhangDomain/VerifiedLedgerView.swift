import Foundation

/// **已验证账本视图**：一次一致读出来的、完整性干净的账本切片。
///
/// 与 `VerifiedEvents` 的分工：
///   · `VerifiedEvents` 只保证"事件集完整"（余额重放用）；
///   · `VerifiedLedgerView` 保证**账户 + 交易 + 事件 + 分类 + 标签 + 版本**都来自**同一个读事务**、
///     且没有坏行被隔离。这是"派生引擎可以放心消费"的最小可信单位。
///
/// 为什么需要它（本轮新增）：`refresh()` 原先先用一致读拿账户/交易/版本，再**另读一次**事件表——
/// 两次读取之间若有写入，重放用的"事件"对应的就不是那批"交易"。类型化之后，
/// 构造失败（nil）就代表"这次别发布数字"，而不是靠调用方自己记得比对版本。
public struct VerifiedLedgerView: Sendable {
    public let accounts: [Account]
    public let transactions: [Transaction]
    public let events: [EconomicEvent]
    public let categories: [CategoryRecord]
    public let beneficiaryTags: [BeneficiaryTag]
    public let ledgerVersion: Int64
    public let ledgerGeneration: Int64
    public let analysisVersion: Int64

    /// 只有"完整性干净"的一致读才能构造成功。
    public init?(
        accounts: [Account],
        transactions: [Transaction],
        events: [EconomicEvent],
        categories: [CategoryRecord],
        beneficiaryTags: [BeneficiaryTag],
        ledgerVersion: Int64,
        ledgerGeneration: Int64,
        analysisVersion: Int64,
        integrity: LedgerIntegritySummary
    ) {
        guard integrity.isClean else { return nil }
        self.accounts = accounts
        self.transactions = transactions
        self.events = events
        self.categories = categories
        self.beneficiaryTags = beneficiaryTags
        self.ledgerVersion = ledgerVersion
        self.ledgerGeneration = ledgerGeneration
        self.analysisVersion = analysisVersion
    }

    /// 供 `replayVerified` 使用的已验证事件（版本与视图一致）。
    public var verifiedEvents: VerifiedEvents? {
        VerifiedEvents(events: events, ledgerVersion: ledgerVersion, integrity: .clean)
    }
}
