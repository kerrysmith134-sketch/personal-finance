import Foundation
import YuzhangDomain

/// **财务状态快照**：一份可以追溯、可以判断"是否完整"的财务事实。
///
/// 审计 P0-3 的核心主张：输入数据不完整时，系统必须能**说清楚**这份状态是什么、
/// 依据哪个账本版本、有没有跳过坏行——而不是把"重放时静默跳过几条"藏起来，
/// 然后让上层把结果当成确定事实去发布。
///
/// 三条纪律：
///   1. **余额只有一个来源**：本快照的 `balances` 来自 `FinancialStateEngine.replay`
///      （逐事件重放，含历史所有月份、含校准 adjustment 的增减方向）；
///      引擎不再各自用"期初余额 + 本月净流"重算一套（那会漏掉跨月与校准）。
///   2. **完整性必须传播**：`integrity` 非空 → `completeness = .degraded`，
///      上层不得把 degraded 的结果当确定性结论。
///   3. **版本必须绑定**：`ledgerVersion` 与产生它的账本版本一致；不一致的快照
///      在使用方看来应是 `.unknown`（不能拿旧版本的数据当新数据）。
public struct FinancialSnapshot: Hashable, Sendable {
    public enum Completeness: String, Hashable, Sendable {
        /// 读取与重放都没有跳行、版本一致。
        case complete
        /// 有坏行被隔离或事件被跳过：结果可用但**不完整**。
        case degraded
        /// 不知道（没有快照 / 重放失败 / 版本对不上）。
        case unknown
    }

    public let id: UUID
    public let ledgerVersion: Int64
    /// 账本世代（擦除时 +1，C-05）。版本在擦除后归 0，
    /// 只有"版本 + 世代"一起才能判定这份快照是否还属于当前账本。
    public let ledgerGeneration: Int64
    /// 账户 → 余额（账户币种 minor units，可负）。
    public let balances: [AccountID: Int64]
    /// 现金类账户合计（.cash / .bank / .eWallet，仅同一币种；当前口径 CNY）。
    public let cashTotalMinor: Int64
    public let completeness: Completeness
    public let integrity: LedgerIntegritySummary
    public let findings: [String]
    public let computedAt: Date

    public init(
        id: UUID = UUID(),
        ledgerVersion: Int64,
        ledgerGeneration: Int64 = 0,
        balances: [AccountID: Int64],
        cashTotalMinor: Int64,
        completeness: Completeness,
        integrity: LedgerIntegritySummary,
        findings: [String],
        computedAt: Date
    ) {
        self.id = id
        self.ledgerVersion = ledgerVersion
        self.ledgerGeneration = ledgerGeneration
        self.balances = balances
        self.cashTotalMinor = cashTotalMinor
        self.completeness = completeness
        self.integrity = integrity
        self.findings = findings
        self.computedAt = computedAt
    }

    public func balance(of accountID: AccountID) -> Int64? { balances[accountID] }

    /// 这份快照能否被当作**确定性**结论的依据。
    public var isTrustworthy: Bool { completeness == .complete }
}

public enum FinancialSnapshotBuilder {
    /// 从账本事实构建快照。**重放失败就抛错**，绝不返回"部分余额"。
    ///
    /// - Parameters:
    ///   - accounts: 全部账户（归档账户也要传：历史事件的效应可能落在它们身上）
    ///   - events: 已读取的事件（Data 层已把坏事件隔离，隔离条数在 `integrity` 里）
    ///   - integrity: 本次读取的完整性摘要
    public static func build(
        accounts: [Account],
        events: [EconomicEvent],
        ledgerVersion: Int64,
        ledgerGeneration: Int64 = 0,
        integrity: LedgerIntegritySummary = .clean,
        now: Date = Date()
    ) throws -> FinancialSnapshot {
        let state = try FinancialStateEngine.replay(
            accounts: accounts, events: events, ledgerVersion: ledgerVersion
        )

        var balances: [AccountID: Int64] = [:]
        balances.reserveCapacity(state.balances.count)
        for balance in state.balances {
            balances[balance.accountID] = balance.balance.minorUnits
        }

        // 现金类账户合计：只加**同一币种**（多币种直接相加是审计 C-01/B 线的 P0）。
        // 当前产品口径是本位币 CNY；其它币种账户不计入（它们不该被当成人民币花）。
        // 只算**在用**的现金类账户：归档账户的余额不该被当成"能花的钱"
        // （审计 C-03：现金账户筛选必须统一处理归档状态）。
        // 但它们的余额仍保留在 `balances` 里——历史事件可能落在归档账户上。
        var cashLike = accounts.filter {
            ($0.type == .cash || $0.type == .bank || $0.type == .eWallet)
                && $0.currency == .cny
                && $0.status == .active
        }
        cashLike.sort { $0.id.rawValue.uuidString < $1.id.rawValue.uuidString }  // 确定顺序
        var total: Int64 = 0
        for account in cashLike {
            let (next, overflow) = total.addingReportingOverflow(balances[account.id] ?? account.initialBalanceMinor)
            guard !overflow else { throw LedgerError.amountOverflow }
            total = next
        }

        var findings: [String] = []
        if let description = integrity.degradationDescription { findings.append(description) }
        // 归档账户的历史效应仍参与重放（这是对的），但余额不再计入"可用现金"——
        // 这里只做记录，避免以后有人把"合计变小了"误判成 bug。
        let archived = accounts.filter { $0.status == .archived }.count
        if archived > 0 { findings.append("\(archived) 个归档账户的余额不计入可用现金") }

        return FinancialSnapshot(
            ledgerVersion: ledgerVersion,
            ledgerGeneration: ledgerGeneration,
            balances: balances,
            cashTotalMinor: total,
            completeness: integrity.isClean ? .complete : .degraded,
            integrity: integrity,
            findings: findings,
            computedAt: now
        )
    }
}
