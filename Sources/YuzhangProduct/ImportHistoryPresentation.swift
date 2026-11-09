import Foundation
import YuzhangDomain
import YuzhangShared

// 导入记录的用户可见呈现（AppModel 第二梯队第五批）。
//
// 背景：`import_batches` 自导入批次留痕上线起一直在写（进程被杀也能诚实收尾），
// AppModel 的注释承诺「用户之后能查到上次导入进了多少、失败多少」——
// 但 `fetchImportBatches` **全仓零调用**，没有任何界面读它：数据在，承诺没兑现。
// 这里把「批次 → 一行人话」抽成可测的纯函数，我的页只负责渲染。

public enum ImportHistoryPresentation {
    /// 平台名：已知来源给人话，未知来源**原样显示**（不猜、不编）。
    public static func platformLabel(_ sourceKind: String) -> String {
        switch sourceKind.lowercased() {
        case "alipay": return "支付宝"
        case "wechat": return "微信"
        case "unknown": return "账单文件"
        default: return sourceKind
        }
    }

    /// 未收尾 / 整批失败要明说。
    ///
    /// - running：进程被杀留下的批次。不说清用户不知道为什么"没导完"；
    /// - failed：**整批**失败（异常收尾），与"个别行失败"（failedCount）是两回事——
    ///   所以措辞用「整批失败」，避免与「失败 N 笔」混淆。
    public static func statusLabel(_ status: ImportBatch.Status) -> String? {
        switch status {
        case .running: return "未完成"
        case .failed: return "整批失败"
        case .completed: return nil
        }
    }

    /// 一行摘要：日期 · 平台 · 结果计数（为 0 的分支不出现，全 0 时说「导入 0 笔」）。
    public static func summary(for batch: ImportBatch, timeZone: TimeZone) -> String {
        var parts = [
            DateText.monthDay(batch.startedAt, timeZone: timeZone),
            platformLabel(batch.sourceKind),
        ]
        var result: [String] = []
        if batch.imported > 0 { result.append("导入 \(batch.imported) 笔") }
        if batch.duplicatesSkipped > 0 { result.append("跳过重复 \(batch.duplicatesSkipped) 笔") }
        if batch.failedCount > 0 { result.append("失败 \(batch.failedCount) 笔") }
        parts.append(result.isEmpty ? "导入 0 笔" : result.joined(separator: "，"))
        if let status = statusLabel(batch.status) { parts.append(status) }
        return parts.joined(separator: " · ")
    }

    /// 只展示最近 N 条（我的页不铺满整页；store 已按时间倒序返回）。
    public static func recent(_ batches: [ImportBatch], limit: Int = 5) -> [ImportBatch] {
        Array(batches.prefix(max(0, limit)))
    }
}
