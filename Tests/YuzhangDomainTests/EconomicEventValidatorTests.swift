import XCTest
@testable import YuzhangDomain

/// P0-2：经济事件语义校验器。
///
/// 每条用例都对应审计指出的一个"安静的错误"形态——它们都不会抛错，
/// 只会让账本看起来正常而事实是错的。
final class EconomicEventValidatorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)
    private func account(_ name: String = "现金", _ currency: CurrencyCode = .cny) -> Account {
        Account(name: name, type: .cash, currency: currency)
    }
    private func transaction(
        type: TransactionType, accountID: AccountID, amount: Int64 = 3_500,
        destination: AccountID? = nil
    ) -> Transaction {
        Transaction(
            accountID: accountID, destinationAccountID: destination, type: type,
            amount: Money(unchecked: amount, currency: .cny), occurredAt: now, source: .manual
        )
    }
    private func event(
        type: EconomicEventType, transactionID: TransactionID,
        effects: [EconomicEffect]
    ) -> EconomicEvent {
        EconomicEvent(transactionID: transactionID, type: type, effects: effects, occurredAt: now)
    }
    private func effect(_ accountID: AccountID, _ direction: EffectDirection, _ amount: Int64, _ currency: CurrencyCode = .cny) -> EconomicEffect {
        EconomicEffect(accountID: accountID, direction: direction, amount: Money(unchecked: amount, currency: currency))
    }

    // MARK: - 合法事件不许被误杀

    func testValidExpenseHasNoIssues() {
        let wallet = account()
        let tx = transaction(type: .expense, accountID: wallet.id)
        let ev = event(type: .expense, transactionID: tx.id, effects: [effect(wallet.id, .decrease, 3_500)])
        XCTAssertEqual(
            EconomicEventValidator.writeIssues(for: ev, transaction: tx, accounts: [wallet.id: wallet]),
            []
        )
    }

    func testValidTransferHasNoIssues() {
        let from = account("工资卡")
        let to = account("支付宝")
        let tx = transaction(type: .transfer, accountID: from.id, destination: to.id)
        let ev = event(type: .transfer, transactionID: tx.id, effects: [
            effect(from.id, .decrease, 3_500),
            effect(to.id, .increase, 3_500),
        ])
        XCTAssertEqual(
            EconomicEventValidator.writeIssues(
                for: ev, transaction: tx, accounts: [from.id: from, to.id: to]
            ),
            []
        )
    }

    // MARK: - 空效应（事件存在却不动余额）

    func testEventWithoutEffectsIsRejected() {
        let wallet = account()
        let tx = transaction(type: .expense, accountID: wallet.id)
        let ev = event(type: .expense, transactionID: tx.id, effects: [])
        let issues = EconomicEventValidator.writeIssues(for: ev, transaction: tx, accounts: [wallet.id: wallet])
        XCTAssertEqual(issues.map(\.kind), [.noEffects])
    }

    // MARK: - 方向错（支出涨余额这种）

    func testWrongDirectionForExpenseIsRejected() {
        let wallet = account()
        let tx = transaction(type: .expense, accountID: wallet.id)
        let ev = event(type: .expense, transactionID: tx.id, effects: [effect(wallet.id, .increase, 3_500)])
        let issues = EconomicEventValidator.writeIssues(for: ev, transaction: tx, accounts: [wallet.id: wallet])
        XCTAssertTrue(issues.contains { $0.kind == .wrongDirection })
    }

    // MARK: - 转账形状

    func testTransferWithSingleEffectIsRejected() {
        let from = account("工资卡")
        let to = account("支付宝")
        let tx = transaction(type: .transfer, accountID: from.id, destination: to.id)
        let ev = event(type: .transfer, transactionID: tx.id, effects: [effect(from.id, .decrease, 3_500)])
        let issues = EconomicEventValidator.writeIssues(
            for: ev, transaction: tx, accounts: [from.id: from, to.id: to]
        )
        XCTAssertTrue(issues.contains { $0.kind == .wrongEffectCount })
    }

    func testTransferWithMismatchedAmountsIsRejected() {
        let from = account("工资卡")
        let to = account("支付宝")
        let tx = transaction(type: .transfer, accountID: from.id, destination: to.id)
        let ev = event(type: .transfer, transactionID: tx.id, effects: [
            effect(from.id, .decrease, 3_500),
            effect(to.id, .increase, 9_900),   // 双边不等
        ])
        let issues = EconomicEventValidator.writeIssues(
            for: ev, transaction: tx, accounts: [from.id: from, to.id: to]
        )
        XCTAssertTrue(issues.contains { $0.kind == .transferAmountMismatch })
    }

    // MARK: - 币种 / 金额 / 引用

    func testCurrencyMismatchIsRejected() {
        let cny = account("现金", .cny)
        let tx = transaction(type: .expense, accountID: cny.id)
        // 效应写成美元（账户是人民币）
        let ev = event(type: .expense, transactionID: tx.id, effects: [effect(cny.id, .decrease, 3_500, .usd)])
        let issues = EconomicEventValidator.writeIssues(for: ev, transaction: tx, accounts: [cny.id: cny])
        XCTAssertTrue(issues.contains { $0.kind == .currencyMismatch })
    }

    func testNonPositiveEffectIsRejected() {
        let wallet = account()
        let tx = transaction(type: .expense, accountID: wallet.id)
        let ev = event(type: .expense, transactionID: tx.id, effects: [effect(wallet.id, .decrease, 0)])
        let issues = EconomicEventValidator.writeIssues(for: ev, transaction: tx, accounts: [wallet.id: wallet])
        XCTAssertTrue(issues.contains { $0.kind == .nonPositiveEffect })
    }

    func testTransactionReferenceMismatchIsRejected() {
        let wallet = account()
        let tx = transaction(type: .expense, accountID: wallet.id)
        let otherTx = transaction(type: .expense, accountID: wallet.id)
        let ev = event(type: .expense, transactionID: otherTx.id, effects: [effect(wallet.id, .decrease, 3_500)])
        let issues = EconomicEventValidator.writeIssues(for: ev, transaction: tx, accounts: [wallet.id: wallet])
        XCTAssertTrue(issues.contains { $0.kind == .transactionReferenceMismatch })
    }

    // MARK: - 读取路径：历史坏数据只能被"识别"，不能被改写成 adjustment

    func testReadRejectsUnknownEventTypeInsteadOfDegradingToAdjustment() {
        XCTAssertNotNil(EconomicEventValidator.readRejectionReason(rawType: "mystery", hasEffects: true))
        // 合法类型 + 有效应 → 可以参与重放
        XCTAssertNil(EconomicEventValidator.readRejectionReason(rawType: "expense", hasEffects: true))
    }

    func testReadRejectsEventWithoutEffects() {
        XCTAssertNotNil(EconomicEventValidator.readRejectionReason(rawType: "expense", hasEffects: false))
    }
}
