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
        let tolerance = 0.015
        var rows: [[Fragment]] = []
        for fragment in sorted {
            if var last = rows.last, let reference = last.first,
               abs(reference.box.midY - fragment.box.midY) <= tolerance {
                last.append(fragment)
                rows[rows.count - 1] = last
            } else {
                rows.append([fragment])
            }
        }
        return rows.map { row in
            row.sorted { $0.box.minX < $1.box.minX }
                .map(\.text)
                .joined(separator: "  ")
        }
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
        // 兜底（真实小票踩到过）：整张票没有可识别的合计关键词（OCR 把"合计"读错、或版式特殊），
        // 此时**绝不能取第一个数字**——那是一道菜的价格。消费小票的总金额一定 ≥ 任何单项，
        // 因此取"票面最大合理金额"作为估计，并标注为最低置信度、请用户核对。
        if let largest = maxPlausibleAmount(in: lines) {
            return ReceiptTotal(amountMinor: largest.amount, line: largest.line, keyword: "最大金额",
                                confidence: .low, mismatch: true)
        }
        return nil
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
