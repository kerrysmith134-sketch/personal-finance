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
    /// 账户名 / 转账对方账户名（导出文件里本来就有这两列；此前导入**完全忽略**，
    /// 于是所有账目都落进默认账户、按账户的余额全错）。
    let accountName: String?
    let destinationAccountName: String?
    let idempotencyKey: IdempotencyKey
    /// 这一行在**源文件里的行号**（1 基，含表头）。
    ///
    /// 为什么必须带：`confirm` 阶段的失败（缺对方账户、账户币种不符、外键拒绝…）
    /// 此前一律报 `line: 0`，用户面对"有 3 行导入失败"**无从下手**，
    /// 只能把整个文件重新看一遍。诊断能力直接决定这个功能能不能用。
    let sourceLine: Int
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
    /// 导入过程中**按分类名新建**的分类数（文件里的分类名在本机没有）。
    /// 必须报出来：否则用户的分类表会被悄悄灌入一堆没选过的名字。
    public let categoriesCreated: Int
    /// 同理：**按账户名新建**的账户数（导出文件里有账户列，本机没有就得建）。
    public let accountsCreated: Int
    public let failed: [ImportError]
}

public enum CSVImportError: Error, Equatable, Sendable {
    case malformedHeader
}

public enum CSVImporter {
    public static let header = "id,type,amount,currency,occurred_at,merchant,category,note,source,financial_status,workflow_status"

    /// 解析时**必须存在**的列（其余列可选：缺了按空值处理，多了忽略）。
    static let requiredColumns = ["id", "type", "amount", "currency", "occurred_at", "financial_status"]

    /// 表头 → 列名到下标的映射（列名大小写/空格不敏感）。
    static func columnMap(_ headerFields: [String]) -> [String: Int]? {
        var map: [String: Int] = [:]
        for (index, raw) in headerFields.enumerated() {
            map[raw.trimmingCharacters(in: .whitespaces).lowercased()] = index
        }
        guard requiredColumns.allSatisfy({ map[$0] != nil }) else { return nil }
        return map
    }

    // MARK: - Parse + Validate + Preview

    /// 调试用：暴露内部行解析（Phase 4b 验证后可移除）。
    public static func debugSplit(_ text: String) -> [[String]] {
        splitLines(text)
    }

    /// 金额文本 → Decimal。
    ///
    /// 为什么不能直接 `Decimal(string:)`：
    ///  1) 银行/支付宝导出常带千分位（`1,234.56`），需要先去分隔符；
    ///  2) `Decimal(string:)` 会**部分解析**——"1,234.56" 被吃成 1，
    ///     于是 ¥1,234.56 被静默记成 ¥1.00（少 1000 倍，还不报错）。真实缺陷，已加测试钉住。
    /// 所以：先去分隔符/货币符号，再**整串校验**，只有完全符合金额文法才接受。
    static func parseAmount(_ raw: String) -> Decimal? {
        let cleaned = raw
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "，", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "\u{00A5}", with: "")   // ¥
            .replacingOccurrences(of: "\u{FFE5}", with: "")   // ￥
        guard !cleaned.isEmpty,
              cleaned.range(of: #"^[+-]?\d+(\.\d+)?$"#, options: .regularExpression) != nil else { return nil }
        return Decimal(string: cleaned, locale: Locale(identifier: "en_US_POSIX"))
    }

    public static func preview(_ text: String) -> ImportPreview {
        let text = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
        var valid: [ImportRow] = []
        var errors: [ImportError] = []
        var skippedInactive = 0

        let lines = splitLines(text)
        // **按列名解析，不按下标**。
        // 原先要求"表头逐字等于常量 + 每行正好 11 列"，于是给导出加了两列（转出账户/原始输入）
        // 之后，自己导出的文件**自己都导入不了**（报"表头不符"）——导出/导入闭环直接断掉。
        // 按列名解析之后：列的顺序可以变、多出的列会被忽略，以后加列也不会再断。
        let headerFields = lines.first ?? []
        guard let columns = Self.columnMap(headerFields) else {
            let missing = Self.requiredColumns.filter { name in
                !headerFields.contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == name }
            }
            return ImportPreview(valid: [], errors: [ImportError(line: 1, reason: "表头缺少必需的列：\(missing.joined(separator: ", "))")], skippedInactive: 0)
        }

        func value(_ fields: [String], _ column: String) -> String? {
            guard let index = columns[column], index < fields.count else { return nil }
            let text = fields[index]
            return text.isEmpty ? nil : text
        }

        for (index, fields) in lines.enumerated().dropFirst() {
            let lineNo = index + 1
            guard fields.count == headerFields.count else {
                errors.append(ImportError(line: lineNo, reason: "列数 \(fields.count) 与表头 \(headerFields.count) 不一致")); continue
            }
            guard let idText = value(fields, "id"), let txID = UUID(uuidString: idText) else {
                errors.append(ImportError(line: lineNo, reason: "id 非法")); continue
            }
            guard let typeText = value(fields, "type"), let type = TransactionType(rawValue: typeText) else {
                errors.append(ImportError(line: lineNo, reason: "type 非法: \(value(fields, "type") ?? "")")); continue
            }
            guard let amountText = value(fields, "amount"), let amount = parseAmount(amountText), amount > 0 else {
                errors.append(ImportError(line: lineNo, reason: "amount 非法: \(value(fields, "amount") ?? "")")); continue
            }
            guard let currencyText = value(fields, "currency"), let currency = CurrencyCode(rawValue: currencyText) else {
                errors.append(ImportError(line: lineNo, reason: "currency 非法: \(value(fields, "currency") ?? "")")); continue
            }
            guard let occurredText = value(fields, "occurred_at"), let occurred = ISO8601Format.date(from: occurredText) else {
                errors.append(ImportError(line: lineNo, reason: "occurred_at 非法")); continue
            }
            guard value(fields, "financial_status") == "active" else {
                skippedInactive += 1; continue
            }
            // Normalize：金额 → minor units（恒正）；超 Int64 的巨额行报错而非 trap（R10 发现）
            // **按币种的最小单位换算**（C-35）：日元/韩元没有小数位，一律 ×100 会放大 100 倍。
            let scale = currency.minorUnitScale
            var scaled = amount
            for _ in 0..<scale { scaled *= 10 }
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
                merchantName: value(fields, "merchant"),
                categoryName: value(fields, "category"),
                note: value(fields, "note"),
                accountName: value(fields, "account"),
                destinationAccountName: value(fields, "destination_account"),
                idempotencyKey: IdempotencyKey("import:" + txID.uuidString),
                sourceLine: lineNo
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
        var categoriesCreated = 0
        var accountsCreated = 0
        var failed: [ImportError] = []

        // **可变**：新建账户后要立刻并入本地列表（B-36）。
        // 修前只在循环前读一次账户，后续行用旧快照查名 → 同一份文件里同名账户会被重复创建，
        // 或者找到的是"已存在"的误判（列表里没有 → 再建一个）。
        var accounts = try await ledger.fetchAccounts()
        guard let defaultAccount = accounts.first(where: { $0.isDefault }) ?? accounts.first else {
            throw LedgerError.accountNotFound(AccountID())
        }

        for row in preview.valid {
            do {
                // 账户解析：文件里给了名字就按名字找（找不到就建一个，币种取该行的币种），
                // 没给才回落到默认账户。**这一步以前是缺失的**：所有账目一律进默认账户，
                // 于是"导出再导入"会把现金/银行卡/美元卡混成一个账户。
                var account = defaultAccount
                if let name = row.accountName, !name.isEmpty {
                    account = try await resolveAccount(named: name, currency: row.currency, in: accounts, ledger: ledger)
                    if !accounts.contains(where: { $0.id == account.id }) {
                        accounts.append(account)
                        accountsCreated += 1
                    }
                }
                var destinationID: AccountID?
                if row.type == .transfer {
                    guard let name = row.destinationAccountName, !name.isEmpty else {
                        failed.append(ImportError(line: row.sourceLine, reason: "转账行缺少 destination_account（不知道转给谁）")); continue
                    }
                    let destination = try await resolveAccount(named: name, currency: row.currency, in: accounts, ledger: ledger)
                    if !accounts.contains(where: { $0.id == destination.id }) {
                        accounts.append(destination)
                        accountsCreated += 1
                    }
                    guard destination.id != account.id else {
                        failed.append(ImportError(line: row.sourceLine, reason: "转出与转入是同一个账户")); continue
                    }
                    destinationID = destination.id
                }
                var merchantID: MerchantID?
                if let name = row.merchantName {
                    merchantID = try await merchants.upsertMerchant(name: name, categoryID: nil).id
                }
                var categoryID: CategoryID?
                if let name = row.categoryName {
                    // 建之前先看有没有：没有才计"新建"（否则报告会虚高）
                    let existed = try? await categories.findCategory(named: name)
                    let category = try await categories.ensureCategory(named: name)
                    if existed == nil { categoriesCreated += 1 }
                    categoryID = category.id
                }
                let amount = Money(unchecked: row.amountMinor, currency: row.currency)
                let effect = try await RecordPipeline.resolveEffect(
                    amount: amount, accountCurrency: account.currency, fx: fx
                )
                let effectAmount = effect.amount
                let outcome = try await ledger.recordIfNew(LedgerRecordCommand(
                    id: row.id,
                    idempotencyKey: row.idempotencyKey,
                    type: row.type,
                    amount: amount,
                    effectAmount: effectAmount,
                    fxRate: effect.rate,
                    accountID: account.id,
                    destinationAccountID: destinationID,
                    occurredAt: row.occurredAt,
                    merchantID: merchantID,
                    categoryID: categoryID,
                    note: row.note,
                    source: .importing
                ))
                if outcome.isNew { imported += 1 }
            } catch {
                failed.append(ImportError(line: row.sourceLine, reason: String(describing: error)))
            }
        }
        // 幂等命中走 existingTransaction 分支返回首次结果，不算冲突——用导入前后的差值校正重复数
        let duplicatesSkipped = max(0, preview.valid.count - imported - failed.count)
        return ImportResult(imported: imported, duplicatesSkipped: duplicatesSkipped,
                            categoriesCreated: categoriesCreated, accountsCreated: accountsCreated, failed: failed)
    }

    /// 账户名 → 账户。找不到就建一个（现金账户、用该行币种），并让调用方计入报告。
    /// 为什么不静默塞进默认账户：那会让"导出再导入"把多账户账本压成一个账户——
    /// 用户要的是把数据搬过来，不是把它揉平。
    static func resolveAccount(
        named name: String, currency: CurrencyCode, in accounts: [Account], ledger: any LedgerPort
    ) async throws -> Account {
        // **名字 + 币种**才匹配（C-34）：只按名字会把日元行塞进人民币账户，
        // 随后被 `currencyMismatch` 拒绝，整行导入失败。
        if let existing = accounts.first(where: { $0.name == name && $0.currency == currency }) {
            return existing
        }
        return try await ledger.ensureAccount(name: name, type: .cash, currency: currency)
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
