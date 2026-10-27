import Foundation

/// 账本完整性摘要（Domain 层，纯值）。
///
/// 为什么要在 Domain 而不是复用一个 Data 层类型：财务引擎（Finance）与 UI（Product）
/// 都需要知道"这份数据有没有被隔离过坏行"，但它们不能依赖 Data。
/// Data 层的 `LedgerStore.IntegrityReport` 负责**统计**，本类型负责**传播**。
public struct LedgerIntegritySummary: Hashable, Sendable {
    public var skippedAccounts: Int
    public var skippedTransactions: Int
    public var skippedEvents: Int
    public var skippedEffects: Int
    /// 未知事件类型被隔离的条数（若被当成 adjustment 会直接改余额）。
    public var unknownEventTypes: Int
    /// 没有经济效应被隔离的条数（事件存在却不动余额）。
    public var eventsWithoutEffects: Int
    /// 交易类型未知被隔离的条数（不能当成 expense 参与统计）。
    public var unknownTransactionTypes: Int
    /// 部分效应损坏、整体被隔离的事件条数。
    public var eventsWithPartialEffects: Int

    public init(
        skippedAccounts: Int = 0,
        skippedTransactions: Int = 0,
        skippedEvents: Int = 0,
        skippedEffects: Int = 0,
        unknownEventTypes: Int = 0,
        eventsWithoutEffects: Int = 0,
        unknownTransactionTypes: Int = 0,
        eventsWithPartialEffects: Int = 0
    ) {
        self.skippedAccounts = skippedAccounts
        self.skippedTransactions = skippedTransactions
        self.skippedEvents = skippedEvents
        self.skippedEffects = skippedEffects
        self.unknownEventTypes = unknownEventTypes
        self.eventsWithoutEffects = eventsWithoutEffects
        self.unknownTransactionTypes = unknownTransactionTypes
        self.eventsWithPartialEffects = eventsWithPartialEffects
    }

    public static let clean = LedgerIntegritySummary()

    public var total: Int { skippedAccounts + skippedTransactions + skippedEvents + skippedEffects }

    public var isClean: Bool { total == 0 }

    /// 给用户/日志看的一句人话（按"最危险优先"排序）。
    public var degradationDescription: String? {
        guard !isClean else { return nil }
        var parts: [String] = []
        if unknownEventTypes > 0 { parts.append("\(unknownEventTypes) 条事件类型无法识别（已隔离，未参与计算）") }
        if eventsWithoutEffects > 0 { parts.append("\(eventsWithoutEffects) 条事件没有经济效应（已隔离）") }
        if unknownTransactionTypes > 0 { parts.append("\(unknownTransactionTypes) 条交易类型无法识别（已隔离，未计入统计）") }
        if eventsWithPartialEffects > 0 { parts.append("\(eventsWithPartialEffects) 条事件的部分效应损坏（整条隔离，避免算出少一边的余额）") }
        let other = total - unknownEventTypes - eventsWithoutEffects
            - unknownTransactionTypes - eventsWithPartialEffects
        if other > 0 { parts.append("另有 \(other) 条记录损坏（已隔离）") }
        return parts.joined(separator: "；")
    }
}
