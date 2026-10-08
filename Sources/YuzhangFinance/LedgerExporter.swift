import Foundation
import YuzhangDomain

// 导出（P0 冻结能力：CSV Export / JSON Backup）。
// 导入走同一 Ledger Write Path（Parse→Normalize→Validate→Dedup→Preview→Confirm→LedgerCommand），Phase 4b 实现。

public enum LedgerExporter {
    // MARK: - CSV

    public static func csv(
        transactions: [Transaction],
        merchantNames: [MerchantID: String] = [:],
        categoryNames: [CategoryID: String] = [:]
    ) -> String {
        var rows: [[String]] = [[
            "id", "type", "amount", "currency", "occurred_at",
            "merchant", "category", "note", "source", "financial_status", "workflow_status",
        ]]
        for t in transactions.sorted(by: { $0.occurredAt < $1.occurredAt }) {
            rows.append([
                t.id.rawValue.uuidString,
                t.type.rawValue,
                String(format: "%.2f", Double(t.amount.minorUnits) / 100),
                t.amount.currency.rawValue,
                ISO8601Format.string(from: t.occurredAt),
                t.merchantID.flatMap { merchantNames[$0] } ?? "",
                t.categoryID.flatMap { categoryNames[$0] } ?? "",
                t.note ?? "",
                t.source.rawValue,
                t.financialStatus.rawValue,
                t.workflowStatus.rawValue,
            ])
        }
        return rows.map(csvLine).joined(separator: "\n") + "\n"
    }

    static func csvLine(_ fields: [String]) -> String {
        fields.map { field in
            if field.contains(",") || field.contains("\"") || field.contains("\n") {
                return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return field
        }.joined(separator: ",")
    }

    // MARK: - JSON Backup（完整账本快照；State 由 Replay 重建，docs/01 §8）

    public struct Backup: Codable, Sendable {
        public let schemaVersion: Int
        public let exportedAt: Date
        public let accounts: [Account]
        public let transactions: [Transaction]
        public let events: [EconomicEvent]
    }

    public static func jsonBackup(
        accounts: [Account], transactions: [Transaction], events: [EconomicEvent], exportedAt: Date
    ) throws -> Data {
        let backup = Backup(schemaVersion: 1, exportedAt: exportedAt, accounts: accounts, transactions: transactions, events: events)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    public static func decodeBackup(_ data: Data) throws -> Backup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Backup.self, from: data)
    }
}

enum ISO8601Format {
    // ISO8601DateFormatter 非 Sendable，按调用创建（导出频率低，无热点问题）
    static func string(from date: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")!
        return f.string(from: date)
    }

    /// 兼容带/不带毫秒两种格式（内部存储带毫秒，CSV 导出不带）。
    static func date(from string: String) -> Date? {
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        plain.timeZone = TimeZone(identifier: "UTC")!
        if let d = plain.date(from: string) { return d }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        fractional.timeZone = TimeZone(identifier: "UTC")!
        return fractional.date(from: string)
    }
}
