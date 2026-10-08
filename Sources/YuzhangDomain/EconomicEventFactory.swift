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

        var effects: [EconomicEffect] = []
        switch command.type {
        case .expense:
            effects.append(.init(accountID: account.id, direction: .decrease, amount: command.amount))
        case .income, .refund:
            effects.append(.init(accountID: account.id, direction: .increase, amount: command.amount))
        case .transfer:
            effects.append(.init(accountID: account.id, direction: .decrease, amount: command.amount))
            effects.append(.init(accountID: command.destinationAccountID!, direction: .increase, amount: command.amount))
        }

        return EconomicEvent(
            transactionID: command.id,
            type: EconomicEventType(rawValue: command.type.rawValue) ?? .adjustment,
            effects: effects,
            occurredAt: command.occurredAt
        )
    }

    /// 4-6 步校验：账户 / 金额 / 币种（事务契约的纯函数部分）。
    public static func validate(
        command: LedgerRecordCommand,
        account: Account,
        destination: Account?
    ) throws {
        guard command.amount.minorUnits > 0 else { throw LedgerError.invalidAmount }
        guard command.amount.currency == account.currency else {
            throw LedgerError.currencyMismatchWithAccount(
                expected: account.currency,
                actual: command.amount.currency
            )
        }
        if command.type == .transfer {
            guard let destID = command.destinationAccountID, let dest = destination else {
                throw LedgerError.transferRequiresDestination
            }
            guard destID != account.id else { throw LedgerError.transferSourceEqualsDestination }
            guard dest.currency == command.amount.currency else {
                throw LedgerError.currencyMismatchWithAccount(
                    expected: dest.currency,
                    actual: command.amount.currency
                )
            }
        }
    }
}
