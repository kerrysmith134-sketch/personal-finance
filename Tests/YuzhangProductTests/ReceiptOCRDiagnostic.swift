import XCTest
import Foundation
@testable import YuzhangProduct

/// 诊断工具（不是断言测试）：把真实小票图片过一遍 OCR，打印逐行结果与抽取结论。
///
/// 为什么需要它：真实小票的版式远比伪造样本复杂（多列、折行、会员价、
/// 「应付金额」与数字分处两行）。只看"金额抽错了"这个结果无法判断错在识别
/// 还是错在抽取；把中间结果打出来才能定位。
///
/// 用法：
///   YZ_RECEIPT_IMAGE=/path/to/receipt.jpg swift test --filter ReceiptOCRDiagnostic
final class ReceiptOCRDiagnostic: XCTestCase {
    /// 分辨率对比：降采样上限对识别质量的影响（真实小票文字很小，降采样会先毁掉它）。
    func testDumpResolutionComparison() async throws {
        guard let path = ProcessInfo.processInfo.environment["YZ_RECEIPT_IMAGE"] else {
            throw XCTSkip("未设置 YZ_RECEIPT_IMAGE")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        for maxPixel in [2_400, 4_032] {
            let ocr = try await ReceiptOCR.recognize(imageData: data, maxPixel: maxPixel)
            let total = ReceiptOCR.extractTotal(in: ocr.lines, heights: ocr.lineHeights, amountHeights: ocr.lineAmountHeights)
            print("\n########## maxPixel=\(maxPixel) 行数=\(ocr.lines.count) 金额=\(total?.amountMinor ?? -1) 关键词=\(total?.keyword ?? "nil") 置信=\(total?.confidence.rawValue ?? "nil") 依据=\(total?.line ?? "nil") ##########")
            print(">>> \(ReceiptOCR.orderedPairDebug(in: ocr.lines))")
            for line in ocr.lines { print("| \(line)") }
        }
    }

    /// 原始字块几何：判断行重建错位是"几何本身错位"还是"聚类合并错位"。
    func testDumpRawFragmentGeometry() async throws {
        guard let path = ProcessInfo.processInfo.environment["YZ_RECEIPT_IMAGE"] else {
            throw XCTSkip("未设置 YZ_RECEIPT_IMAGE")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let fragments = try await ReceiptOCR.rawFragments(imageData: data)
        print("\n===== 原始字块（midY 从大到小）=====")
        for f in fragments {
            print(String(format: "midY=%.4f h=%.4f x=[%.3f,%.3f] | %@", f.midY, f.height, f.minX, f.maxX, f.text))
        }
    }

    func testDumpRealReceiptOCR() async throws {
        guard let path = ProcessInfo.processInfo.environment["YZ_RECEIPT_IMAGE"] else {
            throw XCTSkip("未设置 YZ_RECEIPT_IMAGE")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: path))
        let ocr = try await ReceiptOCR.recognize(imageData: data)

        print("\n===== OCR 逐行（共 \(ocr.lines.count) 行；h = 归一化字高）=====")
        for (index, line) in ocr.lines.enumerated() {
            let height = index < ocr.lineHeights.count ? ocr.lineHeights[index] : 0
            let amountHeight = index < ocr.lineAmountHeights.count ? ocr.lineAmountHeights[index] : 0
            print(String(format: "%3d | h=%.4f aH=%.4f | %@", index + 1, height, amountHeight, line))
        }
        print("===== 原始 text 拼接 =====")
        print(ocr.text)
        print("===== 抽取结论 =====")
        if let total = ReceiptOCR.extractTotal(in: ocr.lines, heights: ocr.lineHeights, amountHeights: ocr.lineAmountHeights) {
            print("金额: \(total.amountMinor) 分  依据行: \(total.line)  关键词: \(total.keyword)  置信度: \(total.confidence)  mismatch: \(total.mismatch)")
        } else {
            print("未抽出金额")
        }
        print("字高强调候选: \(String(describing: ReceiptOCR.emphasizedAmount(in: ocr.lines, heights: ocr.lineAmountHeights)))")
        let itemized = ReceiptOCR.itemizedSum(in: ocr.lines)
        print("明细求和: \(itemized.sumMinor) 分 / \(itemized.lineCount) 行")
        print("最大合理金额: \(String(describing: ReceiptOCR.maxPlausibleAmount(in: ocr.lines)))")
        // A/B：语言纠正在中文名称上的效果（金额是否受影响）
        let corrected = try await ReceiptOCR.recognize(imageData: data, usesLanguageCorrection: true)
        print("===== 开启语言纠正（对照）=====")
        for line in corrected.lines { print("| \(line)") }
        print("纠正后抽取: \(String(describing: ReceiptOCR.extractTotal(in: corrected.lines, heights: corrected.lineHeights, amountHeights: corrected.lineAmountHeights)))")

        print("===== 票面金额候选（用户核对用）=====")
        for item in ReceiptOCR.amountCandidates(in: ocr.lines) {
            print("\(item.amountMinor)  <-  \(item.sourceLine)")
        }
        print("===== 逐行金额解析 =====")
        for line in ocr.lines where !ReceiptOCR.parseAmounts(line).isEmpty {
            print("\(ReceiptOCR.parseAmounts(line))  <-  \(line)")
        }
    }
}
