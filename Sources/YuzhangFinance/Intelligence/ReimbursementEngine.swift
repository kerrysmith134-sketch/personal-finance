import Foundation
import YuzhangDomain

// 报销（用户场景："买的东西是可报销的，要记下来不然会忘；报销下来了就应该冲抵"）。
//
// 账务语义（这块最容易做错，写清楚）：
//   · **买的时候**：钱是真的先垫了 → 仍然是一笔 `expense`，**不冲减支出**。
//     同时打上 `reimbursement = .pending`（"这笔等着报销"），用来回答"我还有多少没报"。
//   · **报销到账时**：记一笔 `refund` → `CashflowEngine` 里 `expense -= refund`，支出被冲抵。
//     **不是记成 income**：报销不是你挣的钱，是把你垫的还你。
//     旧口径把它当收入会造成"支出 2000 + 收入 2000"（净支出本应为 0），并虚高储蓄率。
//   · **报不下来**：`.writtenOff`，退出待报销清单，但**不补任何冲减**——它确实是你花的钱。
//
// 为什么不在"标记可报销"时就冲减支出：钱是真先垫了，能不能报下来还不确定。
// 只有报销**真到账**才是事实（INV-01：账本记事实，不记预期）。

/// 待报销与已冲抵的汇总。
public struct ReimbursementSummary: Hashable, Sendable {
    /// 还等着报销的支出合计（`.pending`）。
    public let outstandingMinor: Int64
    /// 等待报销的笔数。
    public let outstandingCount: Int
    /// 已经报下来、且已用 refund 冲抵的合计（`.received`）。
    public let receivedMinor: Int64
    /// 报销不下来的（`.writtenOff`）——用于如实区分"放弃了"与"还在等"。
    public let writtenOffMinor: Int64
    public let currency: CurrencyCode

    public init(
        outstandingMinor: Int64, outstandingCount: Int,
        receivedMinor: Int64, writtenOffMinor: Int64, currency: CurrencyCode
    ) {
        self.outstandingMinor = outstandingMinor
        self.outstandingCount = outstandingCount
        self.receivedMinor = receivedMinor
        self.writtenOffMinor = writtenOffMinor
        self.currency = currency
    }

    public var hasOutstanding: Bool { outstandingCount > 0 }
}

/// 一条"报销冲抵了哪笔支出"的追溯记录。
public struct ReimbursementLink: Hashable, Sendable {
    /// 收到的报销（refund 交易）。
    public let refundTransactionID: TransactionID
    /// 当初那笔可报销支出。
    public let expenseTransactionID: TransactionID
    /// 报销金额（minor units，恒正）。
    public let amountMinor: Int64
}

public enum ReimbursementEngine {
    /// 汇总某币种下的报销状态。**只看 active + confirmed**（与其它口径一致）。
    public static func summary(
        transactions: [Transaction], currency: CurrencyCode
    ) -> ReimbursementSummary {
        var outstanding: Int64 = 0
        var outstandingCount = 0
        var received: Int64 = 0
        var writtenOff: Int64 = 0
        for t in transactions where t.countsTowardTotals {
            guard t.amount.currency == currency else { continue }
            switch t.reimbursement {
            case .pending:
                outstanding += t.amount.minorUnits
                outstandingCount += 1
            case .received:
                received += t.amount.minorUnits
            case .writtenOff:
                writtenOff += t.amount.minorUnits
            case .notApplicable:
                continue
            }
        }
        return ReimbursementSummary(
            outstandingMinor: outstanding, outstandingCount: outstandingCount,
            receivedMinor: received, writtenOffMinor: writtenOff, currency: currency
        )
    }

    /// 还没报销的支出（界面"待报销"清单要按时间给出来，用户才不会忘）。
    /// 最新的在前——"我最近买了显示器"这种记忆是最近的更强。
    public static func outstanding(
        transactions: [Transaction], currency: CurrencyCode? = nil
    ) -> [Transaction] {
        transactions
            .filter { $0.countsTowardTotals && $0.reimbursement.isOutstanding }
            .filter { currency == nil || $0.amount.currency == currency }
            .sorted { $0.occurredAt > $1.occurredAt }
    }

    /// 报销语境判读统一委托 **Domain** 的 `ReimbursementContext`（单一实现，避免两套规则漂移）。
    public static func isReimbursementArrival(_ text: String) -> Bool {
        ReimbursementContext.isArrival(text)
    }

    /// 这笔是"要报销"（垫钱）吗。
    public static func isReimbursable(_ text: String) -> Bool {
        ReimbursementContext.isReimbursable(text)
    }

    /// 匹配置于 Domain（`ReimbursementMatcher`），这里只是转发方便调用。
    public static func bestMatch(
        forReimbursementMinor amountMinor: Int64,
        keywords: [String] = [],
        candidates: [Transaction],
        currency: CurrencyCode? = nil
    ) -> Transaction? {
        ReimbursementMatcher.bestMatch(
            forReimbursementMinor: amountMinor, keywords: keywords,
            candidates: candidates, currency: currency
        )
    }
}
