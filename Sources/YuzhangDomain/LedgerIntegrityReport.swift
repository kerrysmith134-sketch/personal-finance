import Foundation

/// 账本**终局一致性**报告（C-40）。
///
/// 为什么需要它：写入时的不变量（阶段 A）只能保证"新写入是成套的"，
/// 但历史坏数据、被中断的操作、外部修改（备份恢复/手动改库）都会留下**跨行不一致**：
///   · 交易存在但没有可用事件 → 界面看得见、余额里没有（幽灵账）；
///   · 事件指向不存在的交易 / 效应指向不存在的账户；
///   · 转账只剩一条效应（两个账户余额同时错）；
///   · 已冲销/删除的交易仍挂着有效事件，或反之；
///   · 关系链指向不存在的交易。
/// 这些都不是单笔写入能发现的，必须有一个**只读的全账本校验**入口。
public struct LedgerIntegrityReport: Hashable, Sendable, Codable {
    public struct Issue: Hashable, Sendable, Codable {
        public enum Kind: String, Hashable, Sendable, Codable {
            /// 交易没有任何可用事件（或有事件但无效应）→ 无法参与余额重放。
            case ghostTransaction
            /// 事件指向不存在的交易。
            case eventWithoutTransaction
            /// 效应指向不存在的账户。
            case effectWithoutAccount
            /// 转账事件效应数不为 2。
            case transferShapeInvalid
            /// 有效交易挂着已作废事件，或已作废交易仍挂着有效事件。
            case voidStateMismatch
            /// 关系链指向不存在的交易。
            case danglingRelation
            /// 账本元数据行缺失/版本非法。
            case metadataInvalid
        }
        public let kind: Kind
        public let detail: String
        public init(kind: Kind, detail: String) {
            self.kind = kind
            self.detail = detail
        }
    }

    public let ledgerVersion: Int64
    public let ledgerGeneration: Int64
    public let checkedAt: Date
    public let issues: [Issue]

    public init(ledgerVersion: Int64, ledgerGeneration: Int64, checkedAt: Date, issues: [Issue]) {
        self.ledgerVersion = ledgerVersion
        self.ledgerGeneration = ledgerGeneration
        self.checkedAt = checkedAt
        self.issues = issues
    }

    public var isClean: Bool { issues.isEmpty }

    /// 按严重程度给用户/日志的一句话（nil = 干净）。
    public var summary: String? {
        guard !issues.isEmpty else { return nil }
        let kinds = Dictionary(grouping: issues, by: \.kind)
        let parts: [String] = LedgerIntegrityReport.Issue.Kind.allCases.compactMap { kind in
            guard let count = kinds[kind]?.count else { return nil }
            switch kind {
            case .ghostTransaction: return "\(count) 笔交易没有可用事件"
            case .eventWithoutTransaction: return "\(count) 条事件没有对应交易"
            case .effectWithoutAccount: return "\(count) 条效应指向不存在的账户"
            case .transferShapeInvalid: return "\(count) 条转账事件效应数不对"
            case .voidStateMismatch: return "\(count) 处作废状态不一致"
            case .danglingRelation: return "\(count) 条关系链悬空"
            case .metadataInvalid: return "账本元数据异常"
            }
        }
        return parts.joined(separator: "；")
    }
}

public extension LedgerIntegrityReport.Issue.Kind {
    static var allCases: [LedgerIntegrityReport.Issue.Kind] {
        [.ghostTransaction, .eventWithoutTransaction, .effectWithoutAccount,
         .transferShapeInvalid, .voidStateMismatch, .danglingRelation, .metadataInvalid]
    }
}

/// 账本完整性查询能力（校准等"基于余额做计算"的入口需要它）。
public protocol LedgerIntegrityReporting: Sendable {
    func integritySummary() async -> LedgerIntegritySummary
}

/// **已验证的事件集**：只有"事件与完整性一起被检查过"才能构造出来。
///
/// 为什么需要类型而不是只靠函数命名（C-45 的严格版）：
/// 命名约定挡不住"有人把裸 events 传进发布路径"，而类型可以——
/// `FinancialStateEngine.replayVerified` 只接受本类型，调用方必须先拿到它。
///
/// 构造的 `init?` 就是门禁：完整性不干净返回 nil（调用方必须显式处理"账本不完整"），
/// 而不是悄悄降级成一个"看起来能发布"的对象。
public struct VerifiedEvents: Sendable {
    public let events: [EconomicEvent]
    public let ledgerVersion: Int64

    public init?(
        events: [EconomicEvent],
        ledgerVersion: Int64,
        integrity: LedgerIntegritySummary
    ) {
        guard integrity.isClean else { return nil }
        self.events = events
        self.ledgerVersion = ledgerVersion
    }
}
