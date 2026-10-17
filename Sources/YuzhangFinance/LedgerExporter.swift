import Foundation
import YuzhangDomain

// 导出（P0 冻结能力：CSV Export / JSON Backup）。
// 导入走同一 Ledger Write Path（Parse→Normalize→Validate→Dedup→Preview→Confirm→LedgerCommand），Phase 4b 实现。

public enum LedgerExporter {
    // MARK: - CSV

    public static func csv(
        transactions: [Transaction],
        merchantNames: [MerchantID: String] = [:],
        categoryNames: [CategoryID: String] = [:],
        accountNames: [AccountID: String] = [:]
    ) -> String {
        // 列要与"用户能把数据带走"的预期对齐：**转账的对方账户**（否则转账导出后不知道转给谁）、
        // **原始输入**（否则无法追溯这句账是怎么来的）、小票图片文件名。
        // 新字段只在 CSV 里有意义（JSON 备份是完整对象，天然带着）。
        var rows: [[String]] = [LedgerExporterCSVHeader.columns]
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
                accountNames[t.accountID] ?? "",
                t.destinationAccountID.flatMap { accountNames[$0] } ?? "",
                t.rawInput ?? "",
                t.receiptPath ?? "",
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
        /// 分类 ID → 分类名（v2 新增，可选以兼容 v1 文件）。
        ///
        /// 为什么必须带上：分类 ID 是随机 UUID，换机后新库的同类分类**不是同一个 ID**，
        /// 于是恢复出来的账目分类全部悬空（用户看到"分类怎么全乱了"）。
        /// 名字是唯一能跨设备对齐的东西——恢复时按名字重建分类并重连引用。
        public let categoryNames: [String: String]?
        /// 商户 ID → 商户名（v2）。同分类：商户 ID 也是随机 UUID，
        /// 不带名字换机后 `transactions.merchant_id` 满足不了外键。
        public let merchantNames: [String: String]?
        /// 导出时的账本版本（v3 新增，可选以兼容旧文件）。
        /// 有了它，"这份备份是哪一版账本"才可回答；否则撕裂的备份连自查都无从谈起。
        public let ledgerVersion: Int64?
        /// **个人化数据**（v4 新增，可选以兼容旧文件）：
        /// 身份标签、学到的词、小票拆分。
        ///
        /// 曾经是**静默缺口**：备份只装账号/交易/事件，换机后这三类全部丢失，
        /// 而账目看起来完好——备份成功、恢复成功、余额对得上，
        /// 只有用户自己知道"怎么全不认识了"。
        public let personalization: BackupPersonalization?

        public init(
            schemaVersion: Int, exportedAt: Date, accounts: [Account],
            transactions: [Transaction], events: [EconomicEvent],
            categoryNames: [String: String]? = nil,
            merchantNames: [String: String]? = nil,
            ledgerVersion: Int64? = nil,
            personalization: BackupPersonalization? = nil
        ) {
            self.schemaVersion = schemaVersion
            self.exportedAt = exportedAt
            self.accounts = accounts
            self.transactions = transactions
            self.events = events
            self.categoryNames = categoryNames
            self.merchantNames = merchantNames
            self.ledgerVersion = ledgerVersion
            self.personalization = personalization
        }
    }

    public static func jsonBackup(
        accounts: [Account], transactions: [Transaction], events: [EconomicEvent], exportedAt: Date,
        categoryNames: [CategoryID: String] = [:],
        merchantNames: [MerchantID: String] = [:],
        ledgerVersion: Int64? = nil,
        personalization: BackupPersonalization? = nil
    ) throws -> Data {
        let names = categoryNames.isEmpty
            ? nil
            : Dictionary(uniqueKeysWithValues: categoryNames.map { ($0.key.rawValue.uuidString, $0.value) })
        let merchants = merchantNames.isEmpty
            ? nil
            : Dictionary(uniqueKeysWithValues: merchantNames.map { ($0.key.rawValue.uuidString, $0.value) })
        let backup = Backup(
            schemaVersion: 4, exportedAt: exportedAt, accounts: accounts,
            transactions: transactions, events: events,
            categoryNames: names, merchantNames: merchants, ledgerVersion: ledgerVersion,
            personalization: personalization
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    /// 校验一组"要写进备份"的数据是否自洽。
    ///
    /// 为什么需要：导出是**分几次抓取**（账户/交易/事件），中间可能有写入落库，
    /// 于是备份里可能出现"事件指向一笔不在备份里的交易"。这种撕裂的备份文件
    /// 恢复后余额与事实不符，而用户拿到它时毫无察觉。
    /// 返回问题清单（空 = 可以安全写出）。
    public static func validateBackup(
        accounts: [Account], transactions: [Transaction], events: [EconomicEvent]
    ) -> [String] {
        var problems: [String] = []
        let transactionIDs = Set(transactions.map { $0.id.rawValue.uuidString })
        let accountIDs = Set(accounts.map { $0.id.rawValue.uuidString })
        let eventTransactionIDs = Set(events.map { $0.transactionID.rawValue.uuidString })

        for event in events where !transactionIDs.contains(event.transactionID.rawValue.uuidString) {
            problems.append("事件 \(event.id.rawValue.uuidString.prefix(8))… 指向的交易不在备份里")
        }
        for transaction in transactions where !eventTransactionIDs.contains(transaction.id.rawValue.uuidString) {
            problems.append("交易 \(transaction.id.rawValue.uuidString.prefix(8))… 没有对应的余额事件（余额无法重放）")
        }
        for event in events {
            for effect in event.effects where !accountIDs.contains(effect.accountID.rawValue.uuidString) {
                problems.append("事件 \(event.id.rawValue.uuidString.prefix(8))… 引用了不在备份里的账户")
            }
        }
        return Array(Set(problems)).sorted()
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

/// CSV 列（**唯一一份**定义）：表头与每行字段的顺序都由它决定，测试也读它。
/// 列口径要能兑现"用户能把数据带走"：转账对方账户、原始输入、小票图缺一不可。
public enum LedgerExporterCSVHeader {
    public static var columns: [String] {
        [
            "id", "type", "amount", "currency", "occurred_at",
            "merchant", "category", "note", "source", "financial_status", "workflow_status",
            "account", "destination_account", "raw_input", "receipt_path",
        ]
    }

    public static var value: String { columns.joined(separator: ",") }
}
