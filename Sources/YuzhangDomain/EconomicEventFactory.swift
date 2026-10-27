import Foundation

// EconomicEventFactory（纯 Domain 语义，Data/Finance 共用）：
// 把已确认的 LedgerRecordCommand 翻译成经济事件与效应。
// 方向语义在这里落地（docs/02 §2）：Expense→账户 decrease；Income/Refund→increase；
// Transfer→转出 decrease + 转入 increase（双边金额相等）。

public enum EconomicEventFactoryError: Error, Equatable, Sendable {
    case missingDestinationAccount
}

public enum EconomicEventFactory {
    public static func makeEvent(
        for command: LedgerRecordCommand,
        account: Account,
        destination: Account?
    ) throws -> EconomicEvent {
        try validate(command: command, account: account, destination: destination)
        let effectAmount = command.resolvedEffectAmount

        var effects: [EconomicEffect] = []
        switch command.type {
        case .expense:
            effects.append(.init(accountID: account.id, direction: .decrease, amount: effectAmount))
        case .income, .refund:
            effects.append(.init(accountID: account.id, direction: .increase, amount: effectAmount))
        case .transfer:
            effects.append(.init(accountID: account.id, direction: .decrease, amount: effectAmount))
            effects.append(.init(accountID: command.destinationAccountID!, direction: .increase, amount: effectAmount))
        case .adjustment:
            // 方向由调用方给（对账 API 算差额得出），工厂只认账不猜方向
            guard let direction = command.adjustmentDirection else {
                throw LedgerError.adjustmentNeedsDirectionWithoutDestination
            }
            effects.append(.init(accountID: account.id, direction: direction, amount: effectAmount))
        }

        // **未知类型不许静默降级成 `.adjustment`**：那会把"读不懂的交易"变成
        // "一笔改余额的校准"，是最难发现的一类财务错误。今天是 1:1 映射，
        // 但两套枚举一旦分叉，这行就是防线。
        guard let eventType = EconomicEventType(rawValue: command.type.rawValue) else {
            throw LedgerError.invariantViolation(
                "交易类型 \(command.type.rawValue) 无法映射为经济事件类型（不降级）"
            )
        }
        return EconomicEvent(
            transactionID: command.id,
            type: eventType,
            effects: effects,
            occurredAt: command.occurredAt
        )
    }

    /// 4-6 步校验：金额恒正；效应金额（账户币种）与账户匹配；转账双边存在、不同账户。
    /// 原币种 amount 只要求 > 0 —— 跨币种由 effectAmount 携带账户币种。
    public static func validate(
        command: LedgerRecordCommand,
        account: Account,
        destination: Account?
    ) throws {
        guard command.amount.minorUnits > 0 else { throw LedgerError.invalidAmount }
        let effectAmount = command.resolvedEffectAmount
        guard effectAmount.minorUnits > 0 else { throw LedgerError.invalidAmount }
        guard effectAmount.currency == account.currency else {
            throw LedgerError.currencyMismatchWithAccount(
                expected: account.currency,
                actual: effectAmount.currency
            )
        }
        if command.type == .adjustment {
            // 校准只碰一个账户、永不带对方账户；没给方向 = 调用方没算差额，拒绝而不是猜
            guard command.adjustmentDirection != nil else {
                throw LedgerError.adjustmentNeedsDirectionWithoutDestination
            }
            guard command.destinationAccountID == nil else {
                throw LedgerError.adjustmentNeedsDirectionWithoutDestination
            }
        }
        if command.type == .transfer {
            guard let destID = command.destinationAccountID, let dest = destination else {
                throw LedgerError.transferRequiresDestination
            }
            guard destID != account.id else { throw LedgerError.transferSourceEqualsDestination }
            guard dest.currency == effectAmount.currency else {
                throw LedgerError.currencyMismatchWithAccount(
                    expected: dest.currency,
                    actual: effectAmount.currency
                )
            }
        }
    }
}
