import Foundation
import YuzhangDomain

// C12-B v3：负债账单留档（迁移 034）。幂等：同账户同周期覆盖。

extension LedgerStore: LiabilityStatementStoring {
    public func saveLiabilityStatement(_ statement: LiabilityStatement) async throws {
        try db.run(
            """
            INSERT OR REPLACE INTO liability_statements
              (account_id, period_start, period_end, spend_minor, refunds_minor,
               payments_minor, net_increase_minor, created_at)
            VALUES (?,?,?,?,?,?,?,?)
            """,
            [
                .text(statement.accountID.rawValue.uuidString),
                .text(ISO8601.string(from: statement.periodStart)),
                .text(ISO8601.string(from: statement.periodEnd)),
                .int(statement.spendMinor),
                .int(statement.refundsMinor),
                .int(statement.paymentsMinor),
                .int(statement.netIncreaseMinor),
                .text(ISO8601.string(from: statement.createdAt)),
            ]
        )
    }

    public func fetchLiabilityStatements(
        accountID: AccountID, limit: Int = 12
    ) async throws -> [LiabilityStatement] {
        let rows = try db.rows(
            """
            SELECT * FROM liability_statements
            WHERE account_id = ?
            ORDER BY period_start DESC
            LIMIT ?
            """,
            [.text(accountID.rawValue.uuidString), .int(Int64(max(0, limit)))]
        )
        return rows.compactMap { row in
            guard let startText = row["period_start"]?.text,
                  let start = ISO8601.date(from: startText),
                  let endText = row["period_end"]?.text,
                  let end = ISO8601.date(from: endText),
                  let createdText = row["created_at"]?.text,
                  let createdAt = ISO8601.date(from: createdText),
                  let idText = row["account_id"]?.text,
                  let id = UUID(uuidString: idText) else { return nil }
            return LiabilityStatement(
                accountID: AccountID(id), periodStart: start, periodEnd: end,
                spendMinor: row["spend_minor"]?.int ?? 0,
                refundsMinor: row["refunds_minor"]?.int ?? 0,
                paymentsMinor: row["payments_minor"]?.int ?? 0,
                netIncreaseMinor: row["net_increase_minor"]?.int ?? 0,
                createdAt: createdAt
            )
        }
    }
}
