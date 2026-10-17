import Foundation
import YuzhangShared
import CryptoKit
import YuzhangDomain

// 账单格式适配器（docs/09 升级 2，中国区获客必杀）：
// 支付宝/微信账单 CSV → ImportRow → 既有 Preview→Confirm 链路。
// 幂等键 = "bill:<平台>:<交易号>"（平台交易号天然唯一）；交易号经稳定哈希生成交易 ID。
// GBK 编码由 BillTextDecoder 处理（支付宝导出默认 GBK）。

public enum BillTextDecoder {
    /// UTF-8 优先，失败回落 GB18030（支付宝/微信导出编码）。
    public static func decode(_ data: Data) -> String? {
        if let utf8 = String(data: data, encoding: .utf8), !utf8.isEmpty { return utf8 }
        let gb18030Raw = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        let gb18030 = String.Encoding(rawValue: gb18030Raw)
        return String(data: data, encoding: gb18030)
    }
}

/// 稳定 UUID：同一交易号永远映射同一交易 ID（跨设备一致，幂等重导入）。
public func stableUUID(from seed: String) -> UUID {
    let digest = SHA256.hash(data: Data(seed.utf8))
    let bytes = Array(digest.prefix(16))
    var uuid = bytes
    uuid[6] = (uuid[6] & 0x0F) | 0x40 // version 4
    uuid[8] = (uuid[8] & 0x3F) | 0x80 // variant
    return UUID(uuid: (uuid[0], uuid[1], uuid[2], uuid[3], uuid[4], uuid[5], uuid[6], uuid[7],
                       uuid[8], uuid[9], uuid[10], uuid[11], uuid[12], uuid[13], uuid[14], uuid[15]))
}

public protocol BillFormatAdapter: Sendable {
    var platform: String { get }
    /// 探测：前 40 行内是否命中平台标识。
    func detect(_ text: String) -> Bool
    /// 解析为标准导入行（金额恒正 + type 承载方向）。
    /// **跳过的行必须连原因一起返回**：静默丢行等于"少了几笔钱，用户还不知道"。
    func parse(_ text: String, platform: String) -> (rows: [ImportRow], errors: [BillImportError])
}

public struct BillImportError: Hashable, Sendable {
    public let line: Int
    public let reason: String
}

public enum BillImporter {
    /// 自动探测平台并解析；errors 汇总跳过行。
    public static func parse(text: String) -> (rows: [ImportRow], errors: [BillImportError], platform: String?) {
        let adapters: [any BillFormatAdapter] = [AlipayBillAdapter(), WechatBillAdapter()]
        for adapter in adapters where adapter.detect(text) {
            let result = adapter.parse(text, platform: adapter.platform)
            return (result.rows, result.errors, adapter.platform)
        }
        return ([], [BillImportError(line: 1, reason: "未识别的账单格式")], nil)
    }

    static func money(_ raw: String) -> Int64? {
        let cleaned = raw.replacingOccurrences(of: "¥", with: "")
            .replacingOccurrences(of: "￥", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespaces)
        guard let amount = Double(cleaned), amount > 0 else { return nil }
        // 账单文件是**外部输入**：金额字段出现 1e26 会让 Int64 trap → 崩溃。
        // 统一走 `YuanConversion`（非法即 nil，由调用方报"这一行金额读不出来"）。
        return YuanConversion.minorUnits(fromYuan: amount)
    }

    /// 切分一行 CSV。**必须处理引号**：账单里的商品名/备注常含逗号
    /// （如 `"双层堡,可乐"`），按逗号直切会把后面所有列挤错位——
    /// 实测后果是金额列读到别的字段、该行被静默丢弃（一笔账就没了）。
    /// 这里复用 CSV 导入器里那份引号感知的实现（同一件事只有一份实现）。
    static func splitCSVLine(_ line: String) -> [String] {
        CSVImporter.debugSplit(line).first ?? line.components(separatedBy: ",")
    }
}

// MARK: - 支付宝

/// 支付宝导出列序（2026 基准）：
/// 交易号,商家订单号,交易创建时间,付款时间,最近修改时间,交易来源地,类型,交易对方,商品名称,金额（元）,收/支,交易状态
public struct AlipayBillAdapter: BillFormatAdapter {
    public let platform = "alipay"
    private let marker = "支付宝"
    private let headerPrefix = "交易号,商家订单号"

    public init() {}

    public func detect(_ text: String) -> Bool {
        text.contains(marker) && text.contains(headerPrefix)
    }

    public func parse(_ text: String, platform: String) -> (rows: [ImportRow], errors: [BillImportError]) {
        parseGeneric(text: text,
                     billNumberColumn: 0,
                     timeColumn: 3,
                     counterpartyColumn: 7,
                     itemColumn: 8,
                     amountColumn: 9,
                     directionColumn: 10,
                     statusColumn: 11,
                     platform: "alipay")
    }
}

// MARK: - 微信

/// 微信支付导出列序（2026 基准）：
/// 交易时间,交易类型,交易对方,商品,收/支,金额(元),支付方式,当前状态,交易单号,商户单号,备注
public struct WechatBillAdapter: BillFormatAdapter {
    public let platform = "wechat"
    private let marker = "微信支付账单"

    public init() {}

    public func detect(_ text: String) -> Bool {
        text.contains(marker)
    }

    public func parse(_ text: String, platform: String) -> (rows: [ImportRow], errors: [BillImportError]) {
        parseGeneric(text: text,
                     billNumberColumn: 8,
                     timeColumn: 0,
                     counterpartyColumn: 2,
                     itemColumn: 3,
                     amountColumn: 5,
                     directionColumn: 4,
                     statusColumn: 7,
                     platform: "wechat")
    }
}

// MARK: - 通用解析（两家列序不同，语义相同）

extension BillFormatAdapter {
    fileprivate func parseGeneric(
        text: String,
        billNumberColumn: Int,
        timeColumn: Int,
        counterpartyColumn: Int,
        itemColumn: Int,
        amountColumn: Int,
        directionColumn: Int,
        statusColumn: Int,
        platform: String
    ) -> (rows: [ImportRow], errors: [BillImportError]) {
        var rows: [ImportRow] = []
        var errors: [BillImportError] = []
        var sawHeader = false
        var lineNumber = 0
        let dateFormatter = DateFormatter()
        dateFormatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        dateFormatter.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        dateFormatter.locale = Locale(identifier: "en_US_POSIX")

        for line in text.components(separatedBy: .newlines) {
            lineNumber += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if !sawHeader {
                if trimmed.hasPrefix(billNumberColumn == 0 ? "交易号" : "交易时间") { sawHeader = true }
                continue
            }
            let fields = BillImporter.splitCSVLine(trimmed)
            let maxIndex = max(billNumberColumn, max(timeColumn, max(counterpartyColumn, max(itemColumn, max(amountColumn, max(directionColumn, statusColumn))))))
            guard fields.count > maxIndex else {
                errors.append(BillImportError(line: lineNumber, reason: "列数不足（\(fields.count) 列，至少需要 \(maxIndex + 1) 列）"))
                continue
            }

            // 状态过滤：成功交易入账；全额退款 → refund 类型入账（R4 TDD 发现被整行丢弃）
            let status = fields[statusColumn].trimmingCharacters(in: .whitespaces)
            let isRefund = status.contains("退款")
            let direction = fields[directionColumn].trimmingCharacters(in: .whitespaces)
            let isSuccess = status.contains("成功") || status.contains("已确认")
                || status == "已存入零钱" || status == "已存入余额" || status.contains("退款")
            guard isSuccess else {
                errors.append(BillImportError(line: lineNumber, reason: "跳过：状态「\(status)」不是成功交易"))
                continue
            }
            // 方向过滤：不计收支跳过（退款行方向常为 "/"，豁免）
            guard isRefund || direction.contains("收入") || direction.contains("支出") else {
                errors.append(BillImportError(line: lineNumber, reason: "跳过：收/支为「\(direction)」（不计收支）"))
                continue
            }

            guard let amountMinor = BillImporter.money(fields[amountColumn]) else {
                errors.append(BillImportError(line: lineNumber, reason: "金额无法识别：「\(fields[amountColumn])」"))
                continue
            }
            guard let occurred = dateFormatter.date(from: fields[timeColumn].trimmingCharacters(in: .whitespaces)) else {
                errors.append(BillImportError(line: lineNumber, reason: "时间无法识别：「\(fields[timeColumn])」"))
                continue
            }

            let billNumber = fields[billNumberColumn].trimmingCharacters(in: .whitespaces)
            let counterparty = fields[counterpartyColumn].trimmingCharacters(in: .whitespaces)
            let item = fields[itemColumn].trimmingCharacters(in: .whitespaces)
            let merchant = item.isEmpty ? counterparty : item

            let type: TransactionType = isRefund
                ? .refund
                : (direction.contains("收入")
                    ? (status.contains("退款") ? .refund : .income)
                    : .expense)

            rows.append(ImportRow(
                id: TransactionID(stableUUID(from: "bill:\(platform):\(billNumber)")),
                type: type,
                amountMinor: amountMinor,
                currency: .cny,
                occurredAt: occurred,
                merchantName: merchant.isEmpty ? nil : merchant,
                categoryName: nil,
                note: counterparty.isEmpty ? nil : "对方: \(counterparty)",
                // 账单文件里没有账户信息 → 走默认账户（这是合理的默认，不是丢失字段）
                accountName: nil,
                destinationAccountName: nil,
                idempotencyKey: IdempotencyKey("bill:\(platform):\(billNumber)"),
                // 账单适配器逐条产出（不是逐行文本），用条目序号当行号：
                // 用户看到的是"第 N 条"，与文件里的位置一一对应。
                sourceLine: rows.count + 1
            ))
        }
        return (rows, errors)
    }
}
