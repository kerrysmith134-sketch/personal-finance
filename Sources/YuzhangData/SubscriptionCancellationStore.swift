import Foundation
import YuzhangDomain

// 订阅取消记录的持久化（S2）。状态由引擎按账本重算，表只存"用户/代理声明的取消事实"。

extension LedgerStore: SubscriptionCancellationPort {
    public func saveSubscriptionCancellation(_ record: SubscriptionCancellation) async throws {
        try db.run("""
            INSERT OR REPLACE INTO subscription_cancellations
            (id, merchant_id, merchant_name, amount_minor, currency_code, interval_days,
             cancelled_at, expected_next_charge_at, state, verified_at,
             charged_again_transaction_id, created_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?)
            """, [
                .text(record.id.rawValue.uuidString),
                .text(record.merchantID.rawValue.uuidString),
                .text(record.merchantName),
                .int(record.amountMinor),
                .text(record.currency.rawValue),
                .int(Int64(record.intervalDays)),
                .text(ISO8601.string(from: record.cancelledAt)),
                .text(ISO8601.string(from: record.expectedNextChargeAt)),
                .text(record.state.rawValue),
                record.verifiedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                record.chargedAgainTransactionID.map { .text($0.rawValue.uuidString) } ?? .null,
                .text(ISO8601.string(from: record.createdAt)),
            ])
    }

    public func fetchSubscriptionCancellations() async throws -> [SubscriptionCancellation] {
        try db.rows("SELECT * FROM subscription_cancellations ORDER BY created_at DESC")
            .compactMap(Self.cancellationRecord(from:))
    }

    public func deleteSubscriptionCancellation(id: SubscriptionCancellationID) async throws {
        try db.run("DELETE FROM subscription_cancellations WHERE id = ?",
                   [.text(id.rawValue.uuidString)])
    }

    public func updateSubscriptionCancellation(_ record: SubscriptionCancellation) async throws {
        try db.run("""
            UPDATE subscription_cancellations
            SET state = ?, verified_at = ?, charged_again_transaction_id = ?
            WHERE id = ?
            """, [
                .text(record.state.rawValue),
                record.verifiedAt.map { .text(ISO8601.string(from: $0)) } ?? .null,
                record.chargedAgainTransactionID.map { .text($0.rawValue.uuidString) } ?? .null,
                .text(record.id.rawValue.uuidString),
            ])
    }

    private static func cancellationRecord(from row: [String: SQLiteValue]) -> SubscriptionCancellation? {
        func text(_ key: String) -> String? { row[key]?.text }
        guard let idText = text("id"), let id = UUID(uuidString: idText),
              let merchantText = text("merchant_id"), let merchantID = UUID(uuidString: merchantText),
              let merchantName = text("merchant_name"),
              let currencyText = text("currency_code"), let currency = CurrencyCode(rawValue: currencyText),
              let stateText = text("state"),
              let state = SubscriptionCancellationState(rawValue: stateText),
              let cancelledText = text("cancelled_at"), let cancelledAt = ISO8601.date(from: cancelledText),
              let expectedText = text("expected_next_charge_at"),
              let expectedNext = ISO8601.date(from: expectedText),
              let createdText = text("created_at"), let createdAt = ISO8601.date(from: createdText),
              let amount = row["amount_minor"]?.int,
              let interval = row["interval_days"]?.int else { return nil }
        let verifiedAt = text("verified_at").flatMap { ISO8601.date(from: $0) }
        let chargedAgainID = text("charged_again_transaction_id")
            .flatMap { UUID(uuidString: $0) }
            .map { TransactionID($0) }
        return SubscriptionCancellation(
            id: SubscriptionCancellationID(id),
            merchantID: MerchantID(merchantID),
            merchantName: merchantName,
            amountMinor: amount,
            currency: currency,
            intervalDays: Int(interval),
            cancelledAt: cancelledAt,
            expectedNextChargeAt: expectedNext,
            state: state,
            verifiedAt: verifiedAt,
            chargedAgainTransactionID: chargedAgainID,
            createdAt: createdAt
        )
    }
}
