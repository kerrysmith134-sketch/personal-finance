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

    /// 从小票文本里挑出「最可能是消费金额」的那一行（给用户看识别依据 + 优先解析）。
    /// 小票常见的合计行形态：「合计 128.00」「总计：¥128」「应付 45.00」「TOTAL 45.00」。
    public static func likelyTotalLine(in lines: [String]) -> String? {
        let totalKeywords = ["合计", "总计", "应付", "实付", "收款", "total"]
        // 优先含关键词且含数字的行（避免命中"合计"标题而无金额）
        let candidates = lines.filter { line in
            let lower = line.lowercased()
            return totalKeywords.contains { lower.contains($0) }
        }
        return candidates.first { $0.contains(where: \.isNumber) } ?? candidates.first
    }
}
