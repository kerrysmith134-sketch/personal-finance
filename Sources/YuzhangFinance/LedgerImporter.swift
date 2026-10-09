import Foundation
import YuzhangDomain

// CSV 导入（P0 冻结链路，docs/01 §8：Parse→Normalize→Validate→Dedup→Preview→Confirm→LedgerCommand）。
// 幂等：复用导出的交易 ID 作为幂等键（import:<id>）——重复导入同一文件零新增。
// v1 限制（文档化）：入账账户统一用默认账户；transfer 行需要转入账户，本版跳过并报告。

public struct ImportRow: Sendable {
    let id: TransactionID
    let type: TransactionType
    let amountMinor: Int64
    let currency: CurrencyCode
    let occurredAt: Date
    let merchantName: String?
    let categoryName: String?
    let note: String?
    let idempotencyKey: IdempotencyKey
}

public struct ImportError: Hashable, Sendable {
    public let line: Int
    public let reason: String
}

public struct ImportPreview: Sendable {
    public let valid: [ImportRow]
    public let errors: [ImportError]
    /// 非活跃状态（deleted/reversed）行数——v1 不导入历史状态行。
    public let skippedInactive: Int
    public var isValid: Bool { !valid.isEmpty }
}

public struct ImportResult: Sendable {
    public let imported: Int
    public let duplicatesSkipped: Int
    public let failed: [ImportError]
}

public enum CSVImportError: Error, Equatable, Sendable {
    case malformedHeader
}

public enum CSVImporter {
    public static let header = "id,type,amount,currency,occurred_at,merchant,category,note,source,financial_status,workflow_status"

    // MARK: - Parse + Validate + Preview

    /// 调试用：暴露内部行解析（Phase 4b 验证后可移除）。
    public static func debugSplit(_ text: String) -> [[String]] {
        splitLines(text)
    }

    public static func preview(_ text: String) -> ImportPreview {
        let text = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        var valid: [ImportRow] = []
        var errors: [ImportError] = []
        var skippedInactive = 0

        let lines = splitLines(text)
        guard let first = lines.first, first.joined(separator: ",") == header else {
            return ImportPreview(valid: [], errors: [ImportError(line: 1, reason: "表头不符")], skippedInactive: 0)
        }

        for (index, fields) in lines.enumerated().dropFirst() {
            let lineNo = index + 1
            guard fields.count == 11 else {
                errors.append(ImportError(line: lineNo, reason: "列数 \(fields.count) ≠ 11")); continue
            }
            guard let txID = UUID(uuidString: fields[0]) else {
                errors.append(ImportError(line: lineNo, reason: "id 非法")); continue
            }
            guard let type = TransactionType(rawValue: fields[1]) else {
                errors.append(ImportError(line: lineNo, reason: "type 非法: \(fields[1])")); continue
            }
            guard let amount = Decimal(string: fields[2]), amount > 0 else {
                errors.append(ImportError(line: lineNo, reason: "amount 非法: \(fields[2])")); continue
            }
            guard let currency = CurrencyCode(rawValue: fields[3]) else {
                errors.append(ImportError(line: lineNo, reason: "currency 非法: \(fields[3])")); continue
            }
            guard let occurred = ISO8601Format.date(from: fields[4]) else {
                errors.append(ImportError(line: lineNo, reason: "occurred_at 非法")); continue
            }
            guard fields[9] == "active" else {
                skippedInactive += 1; continue
            }
            // Normalize：金额 → minor units（恒正）；超 Int64 的巨额行报错而非 trap（R10 发现）
            let scaled = amount * 100
            guard scaled <= Decimal(Int64.max) else {
                errors.append(ImportError(line: lineNo, reason: "amount 超出可表示范围")); continue
            }
            let minor = NSDecimalNumber(decimal: scaled).rounding(accordingToBehavior: decimalHandler).int64Value
            valid.append(ImportRow(
                id: TransactionID(txID),
                type: type,
                amountMinor: minor,
                currency: currency,
                occurredAt: occurred,
                merchantName: fields[5].isEmpty ? nil : fields[5],
                categoryName: fields[6].isEmpty ? nil : fields[6],
                note: fields[7].isEmpty ? nil : fields[7],
                idempotencyKey: IdempotencyKey("import:" + txID.uuidString)
            ))
        }
        return ImportPreview(valid: valid, errors: errors, skippedInactive: skippedInactive)
    }

    // MARK: - Confirm（走 LedgerPort 唯一写路径；幂等键兜底重复导入）

    /// 账单适配器直接产出的行走同一确认链路。
    @discardableResult
    public static func confirm(
        rows: [ImportRow],
        ledger: any LedgerPort,
        merchants: any MerchantDirectory,
        categories: any CategoryDirectory,
        fx: any FXProvider = ConstantFXProvider()
    ) async throws -> ImportResult {
        try await confirm(ImportPreview(valid: rows, errors: [], skippedInactive: 0),
                          ledger: ledger, merchants: merchants, categories: categories, fx: fx)
    }

    @discardableResult
    public static func confirm(
        _ preview: ImportPreview,
        ledger: any LedgerPort,
        merchants: any MerchantDirectory,
        categories: any CategoryDirectory,
        fx: any FXProvider = ConstantFXProvider()
    ) async throws -> ImportResult {
        var imported = 0
        var failed: [ImportError] = []

        let accounts = try await ledger.fetchAccounts()
        guard let defaultAccount = accounts.first(where: { $0.isDefault }) ?? accounts.first else {
            throw LedgerError.accountNotFound(AccountID())
        }

        for row in preview.valid {
            do {
                if row.type == .transfer {
                    failed.append(ImportError(line: 0, reason: "transfer 行 v1 暂不支持（需转入账户映射）")); continue
                }
                var merchantID: MerchantID?
                if let name = row.merchantName {
                    merchantID = try await merchants.upsertMerchant(name: name, categoryID: nil).id
                }
                var categoryID: CategoryID?
                if let name = row.categoryName {
                    categoryID = try await categories.ensureCategory(named: name).id
                }
                let amount = Money(unchecked: row.amountMinor, currency: row.currency)
                let effectAmount = try await RecordPipeline.resolveEffectAmount(
                    amount: amount, accountCurrency: defaultAccount.currency, fx: fx
                )
                let outcome = try await ledger.recordIfNew(LedgerRecordCommand(
                    id: row.id,
                    idempotencyKey: row.idempotencyKey,
                    type: row.type,
                    amount: amount,
                    effectAmount: effectAmount,
                    accountID: defaultAccount.id,
                    occurredAt: row.occurredAt,
                    merchantID: merchantID,
                    categoryID: categoryID,
                    note: row.note,
                    source: .importing
                ))
                if outcome.isNew { imported += 1 }
            } catch {
                failed.append(ImportError(line: 0, reason: String(describing: error)))
            }
        }
        // 幂等命中走 existingTransaction 分支返回首次结果，不算冲突——用导入前后的差值校正重复数
        let duplicatesSkipped = max(0, preview.valid.count - imported - failed.count)
        return ImportResult(imported: imported, duplicatesSkipped: duplicatesSkipped, failed: failed)
    }

    // MARK: - CSV 解析（处理引号/双写引号/字段内逗号换行）

    static func splitLines(_ text: String) -> [[String]] {
        var records: [[String]] = []
        var field = ""
        var record: [String] = []
        var inQuotes = false

        func endField() { record.append(field); field = "" }
        func endRecord() {
            endField()
            if !(record.count == 1 && record[0].isEmpty) { records.append(record) }
            record = []
        }

        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            if inQuotes {
                if c == "\"" {
                    let next = text.index(after: i)
                    if next < text.endIndex && text[next] == "\"" {
                        field.append("\"")
                        i = text.index(after: next)
                        continue
                    }
                    inQuotes = false
                } else {
                    field.append(c)
                }
            } else {
                switch c {
                case "\"": inQuotes = true
                case ",": endField()
                // CR+LF 在 Swift 中是单个字素簇（grapheme cluster），必须显式匹配（R6 TDD 发现）
                case "\r\n": endRecord()
                case "\r": endRecord() // 孤立 \r（旧 Mac 行尾）也成行（TDD 战役三 R4 发现）
                case "\n": endRecord()
                default: field.append(c)
                }
            }
            i = text.index(after: i)
        }
        if !field.isEmpty || !record.isEmpty { endRecord() }
        return records
    }

    static func date(from string: String) -> Date? {
        ISO8601Format.date(from: string)
    }

    private static let decimalHandler = NSDecimalNumberHandler(
        roundingMode: .plain, scale: 0, raiseOnExactness: false, raiseOnOverflow: false, raiseOnUnderflow: false, raiseOnDivideByZero: false
    )
}
