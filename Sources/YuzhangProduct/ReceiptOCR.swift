import Foundation
import ImageIO
import Vision

// 票据识别记账的第一个环节：设备端 OCR（不上传图片）。
//
// 为什么放 Product 层而不是 App 壳：
//   1) 它是产品能力（不是 App 装配逻辑），理应可被测试覆盖
//   2) 用 ImageIO 解码（跨平台，无 UIKit 依赖）→ 可以在 macOS 上跑真实图片的识别测试
//
// 链路：图片 → Vision OCR → 文本行 → （Product/Finance 解析器）→ TransactionDraft → 确认卡
// 隐私：全部在设备端完成，小票图片与识别文本都不出设备。

public enum ReceiptOCR {
    public struct Result: Sendable, Equatable {
        /// 识别出的完整文本（兜底解析用）。
        public let text: String
        /// 逐行文本（保留行结构：金额常在「合计」行）。
        public let lines: [String]

        public init(text: String, lines: [String]) {
            self.text = text
            self.lines = lines
        }
    }

    public enum OCRError: Error, Equatable {
        case undecodableImage
        case recognitionFailed(String)
    }

    /// 识别图片中的文字。`maxPixel` 控制降采样上限（大图更快，精度足够）。
    public static func recognize(imageData: Data, maxPixel: Int = 2_400) async throws -> Result {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = downsample(source: source, maxPixel: maxPixel)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRError.undecodableImage
        }
        return try await withCheckedThrowingContinuation { continuation in
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: OCRError.recognitionFailed(String(describing: error)))
                    return
                }
                let observations = (request.results ?? []).compactMap { $0 as? VNRecognizedTextObservation }
                continuation.resume(returning: Result(
                    text: observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n"),
                    lines: Self.reconstructLines(from: observations)
                ))
            }
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            // 金额/商户名不做语言纠正：避免 "35" 被"纠正"成别的字
            request.usesLanguageCorrection = false

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try handler.perform([request])
                } catch {
                    continuation.resume(throwing: OCRError.recognitionFailed(String(describing: error)))
                }
            }
        }
    }

    /// 按视觉行重建文本：Vision 会把「合计          45.00」这种大字距排版切成多个 observation，
    /// 直接逐段处理会得到「合计」与「45.00」两条互不相关的行（真实小票必踩）。
    /// 做法：按 y（Vision 坐标 y 向上）聚类成水平带，带内按 x 升序拼接。
    /// 行带容差取图片高度的 1.5%——足以容纳字高差异，又不会把相邻行并掉。
    static func reconstructLines(from observations: [VNRecognizedTextObservation]) -> [String] {
        guard !observations.isEmpty else { return [] }
        struct Fragment { let text: String; let box: CGRect }
        let fragments: [Fragment] = observations.compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            return Fragment(text: text, box: observation.boundingBox)
        }
        // y 从大到小 = 从上到下
        let sorted = fragments.sorted { $0.box.midY > $1.box.midY }
        var rows: [[Fragment]] = []
        // 同一行判定：垂直区间重叠 ≥ 较矮者的 50%。
        // 不用"固定 midY 容差"——小票上「合计」是小字、金额是大字，两者 midY 能差出
        // 半个行高，固定容差会把它们判成两行，导致关键字行读不到金额（真机上踩到过）。
        var rowBounds: [CGRect] = []
        for fragment in sorted {
            if let index = rows.indices.last, overlaps(rowBounds[index], fragment.box) {
                rows[index].append(fragment)
                rowBounds[index] = rowBounds[index].union(fragment.box)
            } else {
                rows.append([fragment])
                rowBounds.append(fragment.box)
            }
        }
        var lines = rows.map { row in
            row.sorted { $0.box.minX < $1.box.minX }
                .map(\.text)
                .joined(separator: "  ")
        }
        // 兜底拼接：OCR 有时把"合计"和金额拆成上下两行（尤其金额用大字号单独居中时）。
        // 关键字行本身没有数字，而下一行是纯数字 → 认定为同一笔，拼起来。
        let keywords = paidKeywords + sumKeywords + subtotalKeywords
        var merged: [String] = []
        var index = 0
        while index < lines.count {
            let current = lines[index]
            let lower = current.lowercased()
            let hasDigit = current.rangeOfCharacter(from: .decimalDigits) != nil
            let isKeywordOnly = !hasDigit && keywords.contains { lower.contains($0.lowercased()) }
            if isKeywordOnly, index + 1 < lines.count,
               lines[index + 1].rangeOfCharacter(from: .letters) == nil,
               lines[index + 1].rangeOfCharacter(from: .decimalDigits) != nil {
                merged.append(current + "  " + lines[index + 1])
                index += 2
                continue
            }
            merged.append(current)
            index += 1
        }
        return merged
    }

    /// 两个包围盒是否属于同一视觉行（垂直重叠足够）。
    static func overlaps(_ a: CGRect, _ b: CGRect) -> Bool {
        let overlap = min(a.maxY, b.maxY) - max(a.minY, b.minY)
        guard overlap > 0 else { return false }
        let shorter = min(a.height, b.height)
        return shorter > 0 && overlap >= shorter * 0.5
    }

    /// 缩略图降采样（ImageIO 原生，跨平台且省内存）。
    static func downsample(source: CGImageSource, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// 小票金额的抽取结果（含"依据行"，供 UI 展示与用户核对）。
    public struct ReceiptTotal: Sendable, Equatable {
        public enum Confidence: String, Sendable {
            case high      // 实付/支付行明确
            case medium    // 合计/总计，或实付与合计不一致
            case low       // 仅兜底命中
        }
        public let amountMinor: Int64
        public let line: String
        public let keyword: String
        public let confidence: Confidence
        /// 实付与合计不一致（真实小票常见：有优惠/抹零），已按实付取值。
        public let mismatch: Bool
    }

    /// 关键词层级：**实际支付的金额**优先于"合计"，"小计"只能兜底。
    /// 真实小票里三者经常并存且不等（原价 50 / 优惠 -5 / 实付 45），
    /// 取错层级就会把原价或小计当成消费额——这正是用户遇到的金额错误。
    static let paidKeywords = ["实付", "应付", "收款", "已付", "微信支付", "支付宝", "云闪付", "现金", "刷卡", "银行卡", "total"]
    static let sumKeywords = ["合计", "总计", "消费金额", "金额"]
    static let subtotalKeywords = ["小计", "小計"]

    /// 抽取消费金额：按层级选行 → 取关键词**之后**的数字 → 支付行与合计行交叉校验。
    public static func extractTotal(in lines: [String]) -> ReceiptTotal? {
        func matches(_ line: String, _ keywords: [String]) -> String? {
            let lower = line.lowercased()
            return keywords.first { lower.contains($0.lowercased()) }
        }
        func numbers(after keyword: String, in line: String) -> [Int64] {
            // 取关键词之后的文本片段里的数字，避免把"3 件 45.00"的 3 当成金额
            let lower = line.lowercased()
            guard let range = lower.range(of: keyword.lowercased()) else {
                return parseAmounts(line)
            }
            return parseAmounts(String(line[range.upperBound...]))
        }

        var paid: (amount: Int64, line: String, keyword: String)?
        var sum: (amount: Int64, line: String, keyword: String)?
        var subtotal: (amount: Int64, line: String, keyword: String)?

        for line in lines {
            if let keyword = matches(line, paidKeywords) {
                if let amount = numbers(after: keyword, in: line).max() { paid = (amount, line, keyword) }
            } else if let keyword = matches(line, sumKeywords) {
                if let amount = numbers(after: keyword, in: line).max() { sum = (amount, line, keyword) }
            } else if let keyword = matches(line, subtotalKeywords) {
                if let amount = numbers(after: keyword, in: line).max() { subtotal = (amount, line, keyword) }
            }
        }

        // 支付行优先；与合计不一致时按实付取值并如实标注（多为优惠/抹零）
        if let paid {
            let mismatch = sum.map { $0.amount != paid.amount } ?? false
            return ReceiptTotal(amountMinor: paid.amount, line: paid.line, keyword: paid.keyword,
                                confidence: mismatch ? .medium : .high, mismatch: mismatch)
        }
        if let sum {
            return ReceiptTotal(amountMinor: sum.amount, line: sum.line, keyword: sum.keyword,
                                confidence: .medium, mismatch: false)
        }
        if let subtotal {
            let total = maxPlausibleAmount(in: lines)
            let mismatch = total.map { $0.amount != subtotal.amount } ?? false
            return ReceiptTotal(amountMinor: subtotal.amount, line: subtotal.line, keyword: subtotal.keyword,
                                confidence: .low, mismatch: mismatch)
        }
        // 兜底一（真实小票踩到过：10 个菜的小票，OCR 把"合计"读错或版式特殊，一个关键词都没命中）。
        // 此时**绝不能取第一个数字**——那是一道菜的单价。列了明细的小票，总金额 = 各行金额之和，
        // 所以先按明细行求和；再在票面上找与之吻合的数字（那几乎必然是合计行）。
        let itemized = itemizedSum(in: lines)
        let largest = maxPlausibleAmount(in: lines)
        if itemized.lineCount >= 2 {
            // 重复计数护栏：小票上若有一个"没被识别的合计行"，它会被当成商品行再加一遍，
            // 于是行和约为最大金额的 2 倍。这种情况取最大金额才是总额。
            if let largest, itemized.sumMinor >= largest.amount * 19 / 10, itemized.sumMinor <= largest.amount * 21 / 10 {
                return ReceiptTotal(amountMinor: largest.amount, line: largest.line, keyword: "最大金额",
                                    confidence: .low, mismatch: true)
            }
            let medium = itemized.sumMinor == largest?.amount
            return ReceiptTotal(amountMinor: itemized.sumMinor, line: itemized.lastLine, keyword: "明细求和",
                                confidence: medium ? .medium : .low, mismatch: !medium)
        }
        // 兜底二：连明细都认不出来，只能取"票面最大合理金额"。
        // 消费小票的总金额一定 ≥ 任何单项，故它是可靠上界；标注最低置信度请用户核对。
        if let largest {
            return ReceiptTotal(amountMinor: largest.amount, line: largest.line, keyword: "最大金额",
                                confidence: .low, mismatch: true)
        }
        return nil
    }

    /// 明细行金额求和。识别"像商品行"的行：含文字 + 恰有一个金额，
    /// 且不是合计/支付行、不是优惠折扣行（parseAmounts 只取正数，优惠行会把钱加反）。
    static func itemizedSum(in lines: [String]) -> (sumMinor: Int64, lineCount: Int, lastLine: String) {
        let exclude = paidKeywords + sumKeywords + subtotalKeywords
            + ["优惠", "折扣", "减免", "抹零", "折后", "找零", "账单", "单号", "订单", "电话", "会员", "桌号", "时间", "日期"]
        var sum: Int64 = 0
        var count = 0
        var last = ""
        for line in lines {
            let lower = line.lowercased()
            if exclude.contains(where: { lower.contains($0.lowercased()) }) { continue }
            let amounts = parseAmounts(line)
            guard amounts.count == 1, let amount = amounts.first, amount > 0 else { continue }
            // 商品行必须带文字说明（纯数字行多半是编号/数量）
            guard line.rangeOfCharacter(from: .letters) != nil else { continue }
            sum += amount
            count += 1
            last = line
        }
        return (sum, count, last)
    }


    /// 票面最大合理金额（排除日期时间与订单号/手机号）——总金额的可靠上界估计。
    static func maxPlausibleAmount(in lines: [String]) -> (amount: Int64, line: String)? {
        var best: (amount: Int64, line: String)?
        for line in lines {
            for amount in parseAmounts(line) where best == nil || amount > best!.amount {
                best = (amount, line)
            }
        }
        return best
    }

    /// 行内金额解析（元 → 分）：排除日期时间（2026-10-10 / 09:12）与长数字串（订单号/手机号）。
    static func parseAmounts(_ text: String) -> [Int64] {
        var results: [Int64] = []
        let cleaned = text.replacingOccurrences(of: ",", with: "")
        guard let regex = try? NSRegularExpression(pattern: "\\d+(?:\\.\\d{1,2})?") else { return [] }
        for match in regex.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
            guard let range = Range(match.range, in: cleaned) else { continue }
            let raw = String(cleaned[range])
            let hasDecimal = raw.contains(".")
            // 无小数点且 ≥5 位：订单号/手机号/流水号，不是金额
            if !hasDecimal && raw.count >= 5 { continue }
            guard let value = Double(raw) else { continue }
            let minor = Int64((value * 100).rounded())
            if minor > 0 { results.append(minor) }
        }
        return results
    }

    /// 兼容旧调用：返回金额依据行（优先实付/合计，其次小计）。
    public static func likelyTotalLine(in lines: [String]) -> String? {
        extractTotal(in: lines)?.line
    }
}
