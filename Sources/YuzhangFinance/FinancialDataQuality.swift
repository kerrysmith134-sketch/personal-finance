import Foundation
import YuzhangDomain
import YuzhangShared

// S5（YuZhang 2.0 工程计划 §7-A）：**财务数据质量引擎**。
//
// 智能分析必须有可信底座：坏行、缺余额、未分类过多、数据积累不足……
// 这些问题如果不出现在界面上，用户会在"看起来正常的数字"上做决定。
//
// 纪律（Fail Closed）：存在**阻断级**问题时，`canGiveDeterministicAdvice = false`——
// 系统应显示"数据不足/不完整"，而不是给一个确定性建议（与既有的结论发布门同口径）。

public enum DataQualitySeverity: String, Sendable, CaseIterable {
    case blocking   // 阻断：数据不可作为确定性结论的基础
    case warning    // 警告：结论可用但要带说明
    case info       // 提示
}

public struct DataQualityIssue: Hashable, Sendable {
    public let title: String
    public let detail: String
    public let severity: DataQualitySeverity
    public let count: Int

    public init(title: String, detail: String, severity: DataQualitySeverity, count: Int) {
        self.title = title
        self.detail = detail
        self.severity = severity
        self.count = count
    }
}

public struct DataQualitySignals: Sendable, Equatable {
    public let transactionCount: Int
    public let uncategorizedCount: Int
    /// 疑似重复（确定性检测器给出的数量；0 = 没发现）。
    public let duplicateSuspectCount: Int
    /// 缺重放余额的账户数（资产负债表会标"不完整"）。
    public let missingBalanceAccountCount: Int
    /// 读取时被隔离的坏行数（迁移/解析失败）。
    public let badRowCount: Int
    /// 已观察天数（决定"数据积累是否足够"）。
    public let daysObserved: Int
    /// 有小票/票据但没关联到交易的条数（可选信号，默认 0）。
    public let unlinkedReceiptCount: Int

    public init(
        transactionCount: Int, uncategorizedCount: Int, duplicateSuspectCount: Int,
        missingBalanceAccountCount: Int, badRowCount: Int, daysObserved: Int,
        unlinkedReceiptCount: Int = 0
    ) {
        self.transactionCount = transactionCount
        self.uncategorizedCount = uncategorizedCount
        self.duplicateSuspectCount = duplicateSuspectCount
        self.missingBalanceAccountCount = missingBalanceAccountCount
        self.badRowCount = badRowCount
        self.daysObserved = daysObserved
        self.unlinkedReceiptCount = unlinkedReceiptCount
    }
}

public struct DataQualityReport: Sendable, Equatable {
    public let issues: [DataQualityIssue]
    /// 能否据此给出确定性建议（阻断级问题 → false）。
    public let canGiveDeterministicAdvice: Bool
    /// 0…100 的质量分（扣分制；只用于展示趋势，不参与财务真值）。
    public let score: Int
    /// 一句话结论（人话，可直接展示）。
    public let headline: String
}

public enum FinancialDataQualityEngine {
    /// 扫描账本，数出"疑似重复"的笔数。与 `DuplicateDetector` 同一判定口径：
    /// 同原始输入（去空白/小写）、24 小时内、仍有效（countsTowardTotals）。
    /// 这里做**全量扫描**（面板用），逐笔检测仍走 `DuplicateDetector`。
    public static func duplicateSuspectCount(
        in transactions: [Transaction], window: TimeInterval = 24 * 3_600
    ) -> Int {
        func normalize(_ text: String) -> String {
            text.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: " ", with: "")
                .lowercased()
        }
        var buckets: [String: [Date]] = [:]
        for transaction in transactions where transaction.countsTowardTotals {
            let key = normalize(transaction.rawInput ?? "")
            guard key.count >= 2 else { continue }
            buckets[key, default: []].append(transaction.occurredAt)
        }
        var suspects = 0
        for dates in buckets.values where dates.count > 1 {
            let sorted = dates.sorted()
            for index in 1..<sorted.count
            where sorted[index].timeIntervalSince(sorted[index - 1]) <= window {
                suspects += 1
            }
        }
        return suspects
    }

    public static func assess(_ signals: DataQualitySignals) -> DataQualityReport {
        var issues: [DataQualityIssue] = []
        var blocking = 0
        var warning = 0

        if signals.badRowCount > 0 {
            blocking += 1
            issues.append(DataQualityIssue(
                title: "有读不出来的行",
                detail: "\(signals.badRowCount) 行数据损坏/无法解析，已隔离；账本可能不完整。",
                severity: .blocking, count: signals.badRowCount
            ))
        }
        if signals.missingBalanceAccountCount > 0 {
            blocking += 1
            issues.append(DataQualityIssue(
                title: "部分账户缺余额",
                detail: "\(signals.missingBalanceAccountCount) 个账户拿不到重放余额；净值与流动性不是准确值。",
                severity: .blocking, count: signals.missingBalanceAccountCount
            ))
        }
        if signals.duplicateSuspectCount > 0 {
            warning += 1
            issues.append(DataQualityIssue(
                title: "疑似重复记账",
                detail: "发现 \(signals.duplicateSuspectCount) 处疑似重复，可能让支出偏高。",
                severity: .warning, count: signals.duplicateSuspectCount
            ))
        }
        let uncategorizedRatio: Double = {
            guard signals.transactionCount > 0 else { return 0 }
            return Double(signals.uncategorizedCount) / Double(signals.transactionCount)
        }()
        if signals.uncategorizedCount > 0, uncategorizedRatio >= 0.2 {
            warning += 1
            issues.append(DataQualityIssue(
                title: "未分类比例偏高",
                detail: "\(signals.uncategorizedCount) 笔还没分类（约 \(Int(uncategorizedRatio * 100))%），分类报表会失真。",
                severity: .warning, count: signals.uncategorizedCount
            ))
        }
        if signals.unlinkedReceiptCount > 0 {
            issues.append(DataQualityIssue(
                title: "票据未关联",
                detail: "\(signals.unlinkedReceiptCount) 张票据还没关联到账目。",
                severity: .info, count: signals.unlinkedReceiptCount
            ))
        }
        if signals.daysObserved < 14 {
            warning += 1
            issues.append(DataQualityIssue(
                title: "数据积累不足",
                detail: "才记录了 \(signals.daysObserved) 天；趋势与预测会不稳定，14 天后更可靠。",
                severity: .warning, count: signals.daysObserved
            ))
        }

        let canAdvise = blocking == 0
        let deduction = Double(blocking) * 40 + Double(warning) * 10 + uncategorizedRatio * 50
        let score = max(0, min(100, Int(100 - deduction.rounded())))
        let headline: String
        if blocking > 0 {
            headline = "数据不完整：先修好下面的问题，我才能给出可靠结论。"
        } else if warning > 0 {
            headline = "数据基本可用，但有 \(warning) 处会让结果偏一点。"
        } else {
            headline = "数据质量良好。"
        }
        return DataQualityReport(
            issues: issues, canGiveDeterministicAdvice: canAdvise,
            score: score, headline: headline
        )
    }
}
