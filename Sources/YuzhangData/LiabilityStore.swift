import Foundation
import YuzhangDomain

// C12-B：负债条款的 SQLite 实现（迁移 033）。actor 串行化。

extension LedgerStore: LiabilityTermsStoring {
    public func saveLiabilityTerms(_ terms: LiabilityTerms) async throws {
        let now = ISO8601.string(from: terms.createdAt)
        var binds: [SQLiteValue] = []
        binds.append(.text(terms.accountID.rawValue.uuidString))
        binds.append(.text(terms.kind.rawValue))
        binds.append(terms.creditLimitMinor.map { SQLiteValue.int($0) } ?? .null)
        binds.append(.int(Int64(terms.aprBps)))
        binds.append(terms.statementDay.map { SQLiteValue.int(Int64($0)) } ?? .null)
        binds.append(terms.dueDay.map { SQLiteValue.int(Int64($0)) } ?? .null)
        binds.append(terms.minimumPaymentBps.map { SQLiteValue.int(Int64($0)) } ?? .null)
        binds.append(terms.minimumPaymentMinor.map { SQLiteValue.int($0) } ?? .null)
        binds.append(terms.originalPrincipalMinor.map { SQLiteValue.int($0) } ?? .null)
        binds.append(terms.monthlyInstallmentMinor.map { SQLiteValue.int($0) } ?? .null)
        binds.append(terms.annualFeeMinor.map { SQLiteValue.int($0) } ?? .null)
        binds.append(terms.originationFeeMinor.map { SQLiteValue.int($0) } ?? .null)
        binds.append(.text(now))
        binds.append(.text(now))
        try db.run(
            """
            INSERT OR REPLACE INTO liability_accounts
              (account_id, kind, credit_limit_minor, apr_bps, statement_day, due_day,
               minimum_payment_bps, minimum_payment_minor, original_principal_minor,
               monthly_installment_minor, annual_fee_minor, origination_fee_minor,
               created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?)
            """,
            binds
        )
    }

    public func fetchLiabilityTerms() async throws -> [LiabilityTerms] {
        let rows = try db.rows("SELECT * FROM liability_accounts ORDER BY created_at ASC")
        return rows.compactMap(Self.liabilityTerms(from:))
    }

    public func fetchLiabilityTerms(accountID: AccountID) async throws -> LiabilityTerms? {
        let rows = try db.rows(
            "SELECT * FROM liability_accounts WHERE account_id = ?",
            [.text(accountID.rawValue.uuidString)]
        )
        return rows.first.flatMap(Self.liabilityTerms(from:))
    }

    public func deleteLiabilityTerms(accountID: AccountID) async throws {
        try db.run(
            "DELETE FROM liability_accounts WHERE account_id = ?",
            [.text(accountID.rawValue.uuidString)]
        )
    }

    private static func liabilityTerms(from row: [String: SQLiteValue]) -> LiabilityTerms? {
        guard let idText = row["account_id"]?.text, let id = UUID(uuidString: idText),
              let kindText = row["kind"]?.text,
              let kind = LiabilityKind(rawValue: kindText),
              let createdText = row["created_at"]?.text,
              let createdAt = ISO8601.date(from: createdText) else { return nil }
        let apr = Int(row["apr_bps"]?.int ?? 0)
        return LiabilityTerms(
            accountID: AccountID(id),
            kind: kind,
            creditLimitMinor: row["credit_limit_minor"]?.int,
            aprBps: apr,
            statementDay: row["statement_day"]?.int.map(Int.init),
            dueDay: row["due_day"]?.int.map(Int.init),
            minimumPaymentBps: row["minimum_payment_bps"]?.int.map(Int.init),
            minimumPaymentMinor: row["minimum_payment_minor"]?.int,
            originalPrincipalMinor: row["original_principal_minor"]?.int,
            monthlyInstallmentMinor: row["monthly_installment_minor"]?.int,
            annualFeeMinor: row["annual_fee_minor"]?.int,
            originationFeeMinor: row["origination_fee_minor"]?.int,
            createdAt: createdAt
        )
    }
}
