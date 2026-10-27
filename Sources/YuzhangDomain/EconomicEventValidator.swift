import Foundation

/// 经济事件的**唯一语义校验器**。
///
/// 为什么需要它（审计 P0-2）：事件语义此前分散在三个地方各写一遍——
/// 工厂在写入时校验形状、Data 层在读取时容忍坏数据、导入/恢复又各有一套；
/// 于是出现三种"安静的降级"：
///   1. 未知事件类型被当成 `.adjustment`（读进来变成一笔余额校准）；
///   2. 缺失效应当成"没有效应"（事件存在但不动任何余额）；
///   3. 转账/退款/校准的形状没有统一断言。
/// 这三种都不会报错，只会让账本"看起来正常但事实是错的"。
///
/// 本类型的契约（与审计方案一致）：
///   · **新写入**：只要有一条 issue 就拒绝写入（`LedgerStore` 抛 `invariantViolation`）；
///   · **历史读取**：不拒绝，但必须被识别出来并计入完整性报告（见 `IntegrityReport`），
///     由上层决定"降级/阻止发布结论"，绝不允许静默当成正常事件参与重放。
public enum EconomicEventValidator {
    public struct Issue: Hashable, Sendable, CustomStringConvertible {
        public enum Kind: String, Hashable, Sendable {
            case noEffects
            case nonPositiveEffect
            case unknownAccount
            case currencyMismatch
            case wrongEffectCount
            case wrongDirection
            case transferAccountsNotDistinct
            case transferAmountMismatch
            case transactionReferenceMismatch
        }

        public let kind: Kind
        public let detail: String

        public init(kind: Kind, detail: String) {
            self.kind = kind
            self.detail = detail
        }

        public var description: String { "\(kind.rawValue)：\(detail)" }
    }

    /// 写入前的严格校验。返回空数组 = 事件在语义上合法。
    ///
    /// - Parameters:
    ///   - accounts: 涉及账户的**本机事实**（用于校验币种一致）；缺账户即报 issue。
    public static func writeIssues(
        for event: EconomicEvent,
        transaction: Transaction,
        accounts: [AccountID: Account]
    ) -> [Issue] {
        var issues: [Issue] = []

        if event.transactionID != transaction.id {
            issues.append(.init(
                kind: .transactionReferenceMismatch,
                detail: "事件指向 \(event.transactionID.rawValue.uuidString) 但交易是 \(transaction.id.rawValue.uuidString)"
            ))
        }

        guard !event.effects.isEmpty else {
            // 空效应 = 事件存在但不动任何余额。宁可拒绝，也不要写出"记账成功但余额没变"。
            issues.append(.init(kind: .noEffects, detail: "事件没有任何经济效应"))
            return issues
        }

        for effect in event.effects {
            if effect.amount.minorUnits <= 0 {
                issues.append(.init(
                    kind: .nonPositiveEffect,
                    detail: "效应金额必须 > 0（实际 \(effect.amount.minorUnits)）"
                ))
            }
            guard let account = accounts[effect.accountID] else {
                issues.append(.init(
                    kind: .unknownAccount,
                    detail: "效应引用了未知账户 \(effect.accountID.rawValue.uuidString)"
                ))
                continue
            }
            if effect.amount.currency != account.currency {
                issues.append(.init(
                    kind: .currencyMismatch,
                    detail: "账户 \(account.name) 是 \(account.currency.rawValue)，效应是 \(effect.amount.currency.rawValue)"
                ))
            }
        }

        switch event.type {
        case .expense:
            issues += singleEffectIssues(event, direction: .decrease, accountID: transaction.accountID)
        case .income, .refund:
            // 退款到账对账户是**增加**；它是不是"商家退款"由退款分配模型决定（P0-6），
            // 这里只校验方向与形状。
            issues += singleEffectIssues(event, direction: .increase, accountID: nil)
        case .adjustment:
            // 校准方向由调用方根据差额算出（increase/decrease 都合法），只校验单效应。
            issues += singleEffectIssues(event, direction: nil, accountID: transaction.accountID)
        case .transfer:
            issues += transferIssues(event, transaction: transaction)
        }
        return issues
    }

    // MARK: - 形状规则

    private static func singleEffectIssues(
        _ event: EconomicEvent,
        direction: EffectDirection?,
        accountID: AccountID?
    ) -> [Issue] {
        guard event.effects.count == 1 else {
            return [.init(kind: .wrongEffectCount, detail: "\(event.type.rawValue) 应恰好 1 条效应（实际 \(event.effects.count)）")]
        }
        let effect = event.effects[0]
        var issues: [Issue] = []
        if let direction, effect.direction != direction {
            issues.append(.init(
                kind: .wrongDirection,
                detail: "\(event.type.rawValue) 的效应方向应为 \(direction.rawValue)（实际 \(effect.direction.rawValue)）"
            ))
        }
        if let accountID, effect.accountID != accountID {
            issues.append(.init(
                kind: .wrongDirection,
                detail: "\(event.type.rawValue) 的效应应落在发起账户（实际落在其它账户）"
            ))
        }
        return issues
    }

    private static func transferIssues(_ event: EconomicEvent, transaction: Transaction) -> [Issue] {
        var issues: [Issue] = []
        guard event.effects.count == 2 else {
            return [.init(kind: .wrongEffectCount, detail: "转账应恰好 2 条效应（实际 \(event.effects.count)）")]
        }
        guard let destinationID = transaction.destinationAccountID else {
            return [.init(kind: .transferAccountsNotDistinct, detail: "转账缺少对方账户")]
        }
        if destinationID == transaction.accountID {
            issues.append(.init(kind: .transferAccountsNotDistinct, detail: "转出与转入是同一账户"))
        }
        let out = event.effects.filter { $0.accountID == transaction.accountID && $0.direction == .decrease }
        let into = event.effects.filter { $0.accountID == destinationID && $0.direction == .increase }
        guard out.count == 1, into.count == 1 else {
            return issues + [.init(
                kind: .wrongDirection,
                detail: "转账需要一条转出（decrease）与一条转入（increase）"
            )]
        }
        if out[0].amount != into[0].amount {
            // 同币种转账双边金额必须相等；跨币种转账当前**显式不支持**（工厂已按币种拒绝），
            // 若将来支持，这里应改为校验 fx 快照而不是"相等"。
            issues.append(.init(
                kind: .transferAmountMismatch,
                detail: "转账双边金额不等（\(out[0].amount.minorUnits) vs \(into[0].amount.minorUnits)）"
            ))
        }
        return issues
    }

    /// 历史读取的轻量诊断：返回"这条事件能否安全参与重放"的原因（nil = 可以）。
    ///
    /// 与 `writeIssues` 分开是因为两者的处理方式不同：
    /// 写入要**拒绝**，读取只能**隔离并上报**（历史坏数据不能因为今天变严就全部读不出来）。
    public static func readRejectionReason(
        rawType: String, hasEffects: Bool, effectCount: Int? = nil
    ) -> String? {
        guard let type = EconomicEventType(rawValue: rawType) else {
            return "未知事件类型「\(rawType)」（不能当成 adjustment 参与重放）"
        }
        guard hasEffects else {
            return "事件没有任何经济效应（不能当成零效应事件参与重放）"
        }
        // **形状也是不变量**：转账必须双边。效应行被删/写坏后只剩一边时，
        // 重放会把两个账户的余额同时算错——而账本看起来完全正常。
        if let effectCount, type == .transfer, effectCount != 2 {
            return "转账事件应有 2 条效应（实际 \(effectCount)）"
        }
        return nil
    }
}
