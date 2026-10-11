import Foundation
import YuzhangShared

// 双源交叉验证：**本机识别 + 云端 OCR** 各抽一次金额，一致才敢说"可信"。
//
// 为什么需要：单个来源都会错，而且错法不同。
//   本机 Vision 的真实错法：店名整行读不出、形近误读（芦笋→芦鲜）、汇总区标签全丢；
//   百度 OCR 的真实错法：把标签与金额拆成两行、金额排在标签之前。
// 两个来源**独立失败**，所以"两边都算出同一个数"是很强的证据；
// 而"两边不一致"本身就是要如实告诉用户的信息——绝不能挑一个看起来顺眼的当结论。
//
// 与既有不变量一致：结论必须能指到来源（INV-16 可追溯），不确定就说不确定，
// 不许用"AI 判读"掩盖不确定性（LLM 只做"从票面数字里选一个"的题，且要过数字防火墙）。

public enum ReceiptVerification {

    /// 两个来源的结论关系。
    public enum Agreement: String, Sendable, Equatable {
        /// 只有一个来源给出了金额（另一个失败或未启用）。
        case singleSource
        /// 两个来源给出同一个金额。
        case agreed
        /// 两个来源给出不同金额——必须请用户核对，不得替用户拍板。
        case disagreed
        /// 都没有金额。
        case none
    }

    public struct Outcome: Sendable, Equatable {
        public let total: ReceiptOCR.ReceiptTotal?
        public let agreement: Agreement
        /// 给用户看的一句话（界面直接展示）。
        public let note: String
        /// 参与本次识别的来源名（按调用顺序）。
        public let sources: [String]
        /// 各来源各自抽到的金额与依据，供"展开核对"。
        public let perSource: [SourceFinding]

        public struct SourceFinding: Sendable, Equatable {
            public let source: String
            public let amountMinor: Int64?
            public let keyword: String?
            public let evidenceLine: String?
        }
    }

    /// 交叉验证一次小票的多个识别来源。
    /// - Parameter findings: (来源名, 识别结果) 列表；第一个视为主要来源。
    public static func reconcile(
        findings: [(source: String, result: ReceiptOCR.Result)]
    ) -> Outcome {
        var extracted: [(source: String, total: ReceiptOCR.ReceiptTotal?)] = []
        for finding in findings {
            let total = ReceiptOCR.extractTotal(
                in: finding.result.lines,
                heights: finding.result.lineHeights,
                amountHeights: finding.result.lineAmountHeights
            )
            extracted.append((finding.source, total))
        }
        let perSource = extracted.map {
            Outcome.SourceFinding(
                source: $0.source,
                amountMinor: $0.total?.amountMinor,
                keyword: $0.total?.keyword,
                evidenceLine: $0.total?.line
            )
        }
        let withAmount = extracted.compactMap { entry -> (source: String, total: ReceiptOCR.ReceiptTotal)? in
            guard let total = entry.total else { return nil }
            return (entry.source, total)
        }
        let names = findings.map(\.source)

        guard let primary = withAmount.first else {
            return Outcome(
                total: nil, agreement: .none,
                note: names.count > 1
                    ? "本机与云端都没读出金额，请手动填一下"
                    : "没读出金额，请手动填一下",
                sources: names, perSource: perSource
            )
        }
        guard withAmount.count > 1 else {
            // 有来源失败了要说清楚，不能让人以为"验证过了"
            let failed = names.filter { name in !withAmount.contains { $0.source == name } }
            let note = failed.isEmpty
                ? "识别依据：\(primary.total.keyword)"
                : "识别依据：\(primary.total.keyword)（\(failed.joined(separator: "、"))没读出金额）"
            return Outcome(
                total: primary.total, agreement: .singleSource,
                note: note, sources: names, perSource: perSource
            )
        }

        let amounts = Set(withAmount.map(\.total.amountMinor))
        if amounts.count == 1, let amount = amounts.first {
            // 两源同值：把置信度提到 high（这正是"双重验证"的收益），但要保留一致这个事实
            let best = withAmount.max { $0.total.confidence.rank < $1.total.confidence.rank }!
            let merged = ReceiptOCR.ReceiptTotal(
                amountMinor: amount,
                line: best.total.line,
                keyword: best.total.keyword,
                confidence: .high,
                mismatch: false
            )
            let amountText = MoneyText.format(minor: amount)
            return Outcome(
                total: merged, agreement: .agreed,
                note: "\(withAmount.map(\.source).joined(separator: "与"))都识别为 \(amountText)",
                sources: names, perSource: perSource
            )
        }

        // 不一致：不替用户拍板。取置信度更高的那个作为**待确认**值，但降级并如实说明两边各读到什么。
        let best = withAmount.max { $0.total.confidence.rank < $1.total.confidence.rank }!
        let described = withAmount
            .map { "\($0.source) \(MoneyText.format(minor: $0.total.amountMinor))" }
            .joined(separator: "、")
        let downgraded = ReceiptOCR.ReceiptTotal(
            amountMinor: best.total.amountMinor,
            line: best.total.line,
            keyword: best.total.keyword,
            confidence: .low,
            mismatch: true
        )
        return Outcome(
            total: downgraded, agreement: .disagreed,
            note: "两个来源不一致（\(described)），已按\(best.source)的结果填，请核对",
            sources: names, perSource: perSource
        )
    }
}

extension ReceiptOCR.ReceiptTotal.Confidence {
    /// 置信度比较用（high > medium > low）。放在这里而不是结构体里，是为了让
    /// ReceiptTotal 保持纯数据形状。
    var rank: Int {
        switch self {
        case .low: return 0
        case .medium: return 1
        case .high: return 2
        }
    }
}
