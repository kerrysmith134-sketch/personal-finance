import Foundation
import YuzhangShared
import os
import ImageIO
@preconcurrency import Vision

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
        /// 每行的归一化字高（行内最高字块 / 图片高度），与 `lines` 一一对应。
        ///
        /// 为什么需要它：真实小票（尤其是烧烤/餐厅的长票）是多列表格，
        /// 菜品名、单价、数量、小计分处不同高度，纯几何行重建必然错位——
        /// 实测「应付金额」标签会和隔壁列的会员价「-15.3」并成一行。
        /// 但**总额几乎总是票面上字号最大的一行**，这个信号不依赖列对齐。
        public let lineHeights: [Double]
        /// 每行「带数字字块」的归一化字高（与 `lines` 一一对应）。
        public let lineAmountHeights: [Double]

        public init(text: String, lines: [String], lineHeights: [Double] = [], lineAmountHeights: [Double] = []) {
            self.text = text
            self.lines = lines
            self.lineHeights = lineHeights
            self.lineAmountHeights = lineAmountHeights
        }
    }

    public enum OCRError: Error, Equatable {
        case undecodableImage
        case recognitionFailed(String)
    }

    /// **一次性 continuation**。
    ///
    /// 为什么必须有：`VNImageRequestHandler.perform` 在请求出错时**会抛**，
    /// 而同一个错误也已经走了 Vision 的 completion 闭包——两条路都 `resume` 就会触发
    /// "SWIFT TASK CONTINUATION MISUSE: resumed multiple times" 断言 → **整个 App 崩溃**
    /// （用户看到的是"一扫小票就闪退"，而不是"识别失败，请重试"）。
    /// 这里把 continuation 包成"只认第一次"：后到的 resume 静默丢弃。
    final class OneShotContinuation<T: Sendable>: @unchecked Sendable {
        private let pending: OSAllocatedUnfairLock<CheckedContinuation<T, Error>?>

        init(_ continuation: CheckedContinuation<T, Error>) {
            pending = OSAllocatedUnfairLock(initialState: continuation)
        }

        func resume(returning value: sending T) {
            let continuation = pending.withLock { current -> CheckedContinuation<T, Error>? in
                let taken = current
                current = nil
                return taken
            }
            continuation?.resume(returning: value)
        }

        func resume(throwing error: Error) {
            let continuation = pending.withLock { current -> CheckedContinuation<T, Error>? in
                let taken = current
                current = nil
                return taken
            }
            continuation?.resume(throwing: error)
        }
    }

    /// 识别图片中的文字。`maxPixel` 控制降采样上限（大图更快，精度足够）。
    public static func recognize(
        imageData: Data,
        maxPixel: Int = 2_400,
        usesLanguageCorrection: Bool = false
    ) async throws -> Result {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = downsample(source: source, maxPixel: maxPixel)
                ?? CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw OCRError.undecodableImage
        }
        return try await withCheckedThrowingContinuation { rawContinuation in
            let continuation = OneShotContinuation(rawContinuation)

            // e5rt（CoreML/ANE 执行引擎）偶发"创建预编译算子失败"：
            // 同进程第二次加载 Vision 模型时尤其常见（实测连扫两张小票必现、
            // 测试进程里第一个 Vision 用例过后其余全挂）。
            // 关键：**重试必须重建 request**——失败发生在 request 内部的预编译算子上，
            // 复用同一个 request 对象重试只会原样再失败一次（我第一版就栽在这）。
            // 仍失败才如实上报；对用户而言这与"识别失败"一致，但概率大幅降低。
            @Sendable func performOnce() throws {
                let request = VNRecognizeTextRequest { request, error in
                    if let error {
                        continuation.resume(throwing: OCRError.recognitionFailed(String(describing: error)))
                        return
                    }
                    let observations = (request.results ?? []).compactMap { $0 as? VNRecognizedTextObservation }
                    let rows = Self.reconstructRows(from: observations)
                    continuation.resume(returning: Result(
                        text: observations.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n"),
                        lines: rows.map(\.text),
                        lineHeights: rows.map(\.height),
                        lineAmountHeights: rows.map(\.amountHeight)
                    ))
                }
                request.recognitionLevel = .accurate
                request.recognitionLanguages = ["zh-Hans", "en-US"]
                // 默认不做语言纠正：避免 "35" 被"纠正"成别的字。
                // 需要读准中文名称时（票头商户名）另跑一次纠正开启的识别——
                // 实测 "红烧黄鱼" 在不纠正时会被读成 "红烧薄魚"（黄/薄 形近）。
                request.usesLanguageCorrection = usesLanguageCorrection

                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                try handler.perform([request])
            }

            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    try performOnce()
                } catch {
                    let description = String(describing: error)
                    guard description.contains("e5rtError") else {
                        continuation.resume(throwing: OCRError.recognitionFailed(description))
                        return
                    }
                    do {
                        try performOnce()
                    } catch {
                        continuation.resume(throwing: OCRError.recognitionFailed(String(describing: error)))
                    }
                }
            }
        }
    }

    /// 按视觉行重建文本：Vision 会把「合计          45.00」这种大字距排版切成多个 observation，
    /// 直接逐段处理会得到「合计」与「45.00」两条互不相关的行（真实小票必踩）。
    /// 做法：按 y（Vision 坐标 y 向上）聚类成水平带，带内按 x 升序拼接。
    /// 行带容差取图片高度的 1.5%——足以容纳字高差异，又不会把相邻行并掉。
    public struct TextRow: Sendable, Equatable {
        public let text: String
        /// 归一化字高（行内最高字块 / 图片高度）。
        public let height: Double
        /// **带数字的那个字块**的归一化字高。
        ///
        /// 为什么不用整行字高：一行里"操作员：13800138000  217.9" 的整行字高会被
        /// 文字部分拉低/拉高，判断"哪笔金额被放大强调"必须只看金额本身的字块。
        /// 真实小票上总额常用超大字号，这是最不依赖版式的信号。
        public let amountHeight: Double
    }

    /// 诊断用：把 Vision 的原始字块（文本 + 位置）打出来。
    ///
    /// 为什么需要它：行重建一旦错位，只看"重建后的行"无法判断是**几何本身就错位**
    /// （标签与金额不同高）还是**聚类算法把相邻行合并了**。必须看原始包围盒才能分辨。
    public struct RawFragment: Sendable {
        public let text: String
        public let midY: Double
        public let height: Double
        public let minX: Double
        public let maxX: Double
    }

    public static func rawFragments(imageData: Data, maxPixel: Int = 2_400) async throws -> [RawFragment] {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = downsample(source: source, maxPixel: maxPixel) else {
            throw OCRError.undecodableImage
        }
        return try await withCheckedThrowingContinuation { rawContinuation in
            let continuation = OneShotContinuation(rawContinuation)
            let request = VNRecognizeTextRequest { request, error in
                if let error {
                    continuation.resume(throwing: OCRError.recognitionFailed(String(describing: error)))
                    return
                }
                let observations = (request.results ?? []).compactMap { $0 as? VNRecognizedTextObservation }
                let fragments = observations.compactMap { observation -> RawFragment? in
                    guard let text = observation.topCandidates(1).first?.string else { return nil }
                    let box = observation.boundingBox
                    return RawFragment(text: text, midY: Double(box.midY), height: Double(box.height),
                                       minX: Double(box.minX), maxX: Double(box.maxX))
                }
                continuation.resume(returning: fragments.sorted { $0.midY > $1.midY })
            }
            request.recognitionLevel = .accurate
            request.recognitionLanguages = ["zh-Hans", "en-US"]
            request.usesLanguageCorrection = false
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            DispatchQueue.global(qos: .userInitiated).async {
                do { try handler.perform([request]) }
                catch { continuation.resume(throwing: OCRError.recognitionFailed(String(describing: error))) }
            }
        }
    }

    /// 兼容旧调用：只要文本。
    static func reconstructLines(from observations: [VNRecognizedTextObservation]) -> [String] {
        reconstructRows(from: observations).map(\.text)
    }

    /// 按视觉行重建文本：Vision 会把「合计          45.00」这种大字距排版切成多个 observation，
    /// 直接逐段处理会得到「合计」与「45.00」两条互不相关的行（真实小票必踩）。
    /// 做法：按 y 聚类成水平带，带内按 x 升序拼接，并记录行高。
    static func reconstructRows(from observations: [VNRecognizedTextObservation]) -> [TextRow] {
        guard !observations.isEmpty else { return [] }
        struct Fragment { let text: String; let box: CGRect }
        let fragments: [Fragment] = observations.compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            return Fragment(text: text, box: observation.boundingBox)
        }
        // y 从大到小 = 从上到下
        let sorted = fragments.sorted { $0.box.midY > $1.box.midY }
        // 行距的自动标定：容差取"字高中位数 × 0.6"。
        // 这个相对容差比定值可靠——不同照片的分辨率/字号差异极大。
        let heights = sorted.map { Double($0.box.height) }.sorted()
        let typicalHeight = heights.isEmpty ? 0.02 : heights[heights.count / 2]
        let tolerance = typicalHeight * 0.6

        var rows: [[Fragment]] = []
        var rowReference: [CGFloat] = []        // 每行的参照 midY（**首个字块**，不随吞并变化）
        for fragment in sorted {
            if let index = rows.indices.last,
               abs(rowReference[index] - fragment.box.midY) <= tolerance {
                rows[index].append(fragment)
            } else {
                rows.append([fragment])
                rowReference.append(fragment.box.midY)
            }
        }
        let result = rows.map { row -> TextRow in
            let text = row.sorted { $0.box.minX < $1.box.minX }.map(\.text).joined(separator: "  ")
            let height = row.map(\.box.height).max() ?? 0
            // 只看"含数字"的字块：金额的强调字号才是有效信号
            let amountHeight = row
                .filter { $0.text.rangeOfCharacter(from: .decimalDigits) != nil }
                .map(\.box.height)
                .max() ?? 0
            return TextRow(text: text, height: Double(height), amountHeight: Double(amountHeight))
        }
        // 兜底拼接：OCR 有时把"合计"和金额拆成上下两行（尤其金额用大字号单独居中时）。
        // 关键字行本身没有数字，而下一行是纯数字 → 认定为同一笔，拼起来。
        let keywords = paidKeywords + sumKeywords + subtotalKeywords
        var merged: [TextRow] = []
        var index = 0
        while index < result.count {
            let current = result[index]
            let lower = current.text.lowercased()
            let hasDigit = current.text.rangeOfCharacter(from: .decimalDigits) != nil
            let isKeywordOnly = !hasDigit && keywords.contains { lower.contains($0.lowercased()) }
            if isKeywordOnly, index + 1 < result.count,
               result[index + 1].text.rangeOfCharacter(from: .letters) == nil,
               result[index + 1].text.rangeOfCharacter(from: .decimalDigits) != nil {
                merged.append(TextRow(text: current.text + "  " + result[index + 1].text,
                                      height: max(current.height, result[index + 1].height),
                                      amountHeight: max(current.amountHeight, result[index + 1].amountHeight)))
                index += 2
                continue
            }
            merged.append(current)
            index += 1
        }
        return merged
    }

    // 行聚类曾用"包围盒垂直重叠 ≥ 较矮者 50%"。已废弃：它要拿**行的并集**做参照，
    // 而并集随吞并不断变大，紧行距的小票会把下一行的字块也吞进来——
    // 实测一张 4032×3024 的餐厅票，金额列被整体串上一行，
    // 「实收」因此取到 0.00（那是「收款」的金额）。现在改用首字块 midY + 相对容差。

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
    /// **顺序即优先级**（越小越优先）：实付/实收是"真正收到的钱"，
    /// 收款/刷卡是支付方式行，应收/合计是折扣前的金额。
    /// 一条小票上常同时出现多个（应收 697 / 优惠 88 / 实收 609 / 收款 0 / 找零 -609），
    /// 取错层级就全错——所以按优先级取最靠前的那一个，而不是"最后遇到的"。
    /// 英文小票（实测踩到）：`TOTAL 128.00 / PAID 118.00` —— **TOTAL 是折扣前的总额**，
    /// PAID 才是实际付掉的。所以 total 归到"总额"层，paid/received 归到"实付"层。
    static let paidKeywords = ["实付", "实收", "已付", "应付", "收款", "微信支付", "支付宝",
                               "云闪付", "现金", "刷卡", "银行卡",
                               "paid", "received", "实收金额"]
    static let sumKeywords = ["应收", "合计", "总计", "品项费", "消费金额", "金额", "total"]
    static let subtotalKeywords = ["小计", "小計"]

    /// 抽取消费金额：按层级选行 → 取关键词**之后**的数字 → 支付行与合计行交叉校验。
    public static func extractTotal(in lines: [String], heights: [Double] = [], amountHeights: [Double] = []) -> ReceiptTotal? {
        func matches(_ line: String, _ keywords: [String]) -> String? {
            let lower = line.lowercased()
            return keywords.first { lower.contains($0.lowercased()) }
        }
        /// 关键词行上的金额：优先取关键词之后的片段，避免把"3 件 45.00"的 3 当成金额；
        /// 该片段没有正数时，再回看整行（OCR 常把金额排在关键词之前）。
        func numbers(after keyword: String, in line: String) -> [Int64] {
            let lower = line.lowercased()
            guard let range = lower.range(of: keyword.lowercased()) else {
                return parseAmounts(line)
            }
            let tail = parseAmounts(String(line[range.upperBound...]))
            return tail.isEmpty ? parseAmounts(line) : tail
        }

        // 字高强调信号：**总额几乎总是票面上字号最大的一行**。
        // 这一条不依赖列对齐，因此对"多列表格 + 折行 + 会员价"的真实长票特别有效
        // （实测烧烤店小票：应付金额标签与隔壁列 -15.3 并成一行，而 217.9 是最大字）。
        // 优先用"金额字块"的字高；没有就退回整行字高。
        // 必须先算出来——关键字行本身没有金额时，它是跨行取值的唯一可靠依据。
        let emphasis = emphasizedAmount(in: lines, heights: amountHeights.isEmpty ? heights : amountHeights)

        // 汇总区的"标签列 ↔ 金额列"按顺序配对（应对金额列整体偏移的小票）
        let orderedPairs = orderedSummaryPairs(in: lines)

        // 仅在"有抵扣行"时才把"实付 0"当成全额抵扣——否则会误伤刷卡小票：
        // 那张真实小票上「收款： -609.00」（刷卡时显示成负数）也满足"非正数"，但它并不需要复核。
        let hasCoverageLine = lines.contains { line in
            ["券", "抵扣", "兑换", "积分", "卡扣", "已兑"].contains { line.contains($0) }
        }
        let paidLineIsZero = hasCoverageLine && lines.contains { line in
            paidKeywords.contains { line.lowercased().contains($0.lowercased()) }
                && !parseAmountTokens(line).isEmpty
                && parseAmountTokens(line).allSatisfy { $0 <= 0 }
        }
        func reviewed(_ total: ReceiptTotal) -> ReceiptTotal {
            guard paidLineIsZero else { return total }
            return ReceiptTotal(amountMinor: total.amountMinor, line: total.line, keyword: total.keyword,
                                confidence: .low, mismatch: true)
        }

        var paid: (amount: Int64, line: String, keyword: String, priority: Int)?
        var sum: (amount: Int64, line: String, keyword: String, priority: Int)?
        var subtotal: (amount: Int64, line: String, keyword: String, priority: Int)?

        for (index, line) in lines.enumerated() {
            if let keyword = matches(line, paidKeywords) {
                if let amount = resolveAmount(keyword: keyword, line: line, index: index, lines: lines,
                                             emphasis: emphasis, ordered: orderedPairs[index]) {
                    paid = better(paid, (amount.value, amount.line, keyword, paidKeywords.firstIndex(of: keyword) ?? 0))
                }
            } else if let keyword = matches(line, sumKeywords) {
                if let amount = resolveAmount(keyword: keyword, line: line, index: index, lines: lines,
                                             emphasis: emphasis, ordered: orderedPairs[index]) {
                    sum = better(sum, (amount.value, amount.line, keyword, sumKeywords.firstIndex(of: keyword) ?? 0))
                }
            } else if let keyword = matches(line, subtotalKeywords) {
                if let amount = resolveAmount(keyword: keyword, line: line, index: index, lines: lines,
                                             emphasis: emphasis, ordered: orderedPairs[index]) {
                    subtotal = better(subtotal, (amount.value, amount.line, keyword, subtotalKeywords.firstIndex(of: keyword) ?? 0))
                }
            }
        }

        // 最后一道合理性护栏：总额不可能比票面上最大的单项还小得多。
        // 实测设备上曾经取到 ¥7，而票面最大金额是 ¥233.20——这种量级明显是抓错了行。
        // 判定用 1/5 而非 1/2，避免误伤"单项很贵但整体打了大折扣"的正常小票。
        func implausiblySmall(_ candidate: Int64) -> Bool {
            guard let largest = maxPlausibleAmount(in: lines)?.amount, largest > 0 else { return false }
            return candidate < largest / 5
        }

        // 支付行优先；与合计不一致时按实付取值并如实标注（多为优惠/抹零）
        if let candidate = paid, implausiblySmall(candidate.amount) {
            // 量级明显不对：不信任这次关键字取值，交给字高强调 / 后续兜底
            paid = nil
        }
        if let paid {
            // 实付行是最强信号（"真正花掉的钱"），本身即可高置信；
            // 但若合计行或"最大字号金额"给出**不同的数**，就有矛盾 → 降级并请用户核对。
            let sumDisagrees = sum.map { $0.amount != paid.amount } ?? false
            let emphasisDisagrees = emphasis.map { $0.amount != paid.amount } ?? false
            let mismatch = sumDisagrees || emphasisDisagrees
            return reviewed(ReceiptTotal(amountMinor: paid.amount, line: paid.line, keyword: paid.keyword,
                                         confidence: mismatch ? .medium : .high, mismatch: mismatch))
        }
        // 汇总区的标签被 OCR 丢掉时（实测芙蓉堂小票：标签一个都没读出来，只剩 5 个裸数字），
        // 关键词层全线失效。这时用**区块内部的算术**认实收：应收 − 优惠 = 实收。
        // 排在关键词层之后、明细求和之前——有关键词时关键词更明确，没关键词时它比"猜哪行像商品行"可靠得多。
        // 票面明确写着"实付 0.00"（券/卡/积分全额抵扣）时，我们却给出别的数 → 必须让用户看一眼。
        // 这类票的真实支出是 0（或早先买券的那笔），静默记成 300 会与那笔重复。
        // 汇总区算术（不依赖标签文字）：标签读错时它比"应收"更接近事实。
        if let regionNet = summaryRegionNet(in: lines), !implausiblySmall(regionNet.amount) {
            if sum == nil || sum!.amount == regionNet.gross {
                let mismatch = regionNet.gross != regionNet.amount
                return reviewed(ReceiptTotal(amountMinor: regionNet.amount, line: regionNet.evidence,
                                             keyword: "汇总区（应收−优惠）", confidence: .medium, mismatch: mismatch))
            }
        }
        if let blockNet = summaryBlockNet(in: lines), !implausiblySmall(blockNet.amount) {
            // 已认出的合计若与区块首数一致，说明这一列就是"应收/优惠/实收/收款/找零"；
            // 不一致则不动这块（宁可退回常规层级，也不做没有依据的覆盖）。
            if sum == nil || sum!.amount == blockNet.gross {
                let mismatch = blockNet.gross != blockNet.amount
                return reviewed(ReceiptTotal(amountMinor: blockNet.amount, line: blockNet.line,
                                             keyword: "汇总区（应收−优惠）", confidence: .medium, mismatch: mismatch))
            }
        }
        if let candidate = sum, implausiblySmall(candidate.amount) {
            sum = nil
        }
        if let sum {
            let mismatch = emphasis.map { $0.amount != sum.amount } ?? false
            return reviewed(ReceiptTotal(amountMinor: sum.amount, line: sum.line, keyword: sum.keyword,
                                         confidence: mismatch ? .low : .medium, mismatch: mismatch))
        }
        if let candidate = subtotal, implausiblySmall(candidate.amount) {
            subtotal = nil
        }
        if let subtotal {
            return reviewed(ReceiptTotal(amountMinor: subtotal.amount, line: subtotal.line, keyword: subtotal.keyword,
                                         confidence: .low, mismatch: true))
        }
        // 没有可识别的关键字：先看字高强调（真实长票的主力信号）。
        // 同样要过量级护栏——实测"第1次打印"里的 1 因为字块高被判成"最大字号金额"，
        // 在票面最大金额 697 元的情况下取 ¥1 显然荒谬。
        if let emphasis, !implausiblySmall(emphasis.amount) {
            return reviewed(ReceiptTotal(amountMinor: emphasis.amount, line: emphasis.line, keyword: "最大字号金额",
                                         confidence: .medium, mismatch: false))
        }
        // 兜底一（真实小票踩到过：10 个菜的小票，OCR 把"合计"读错或版式特殊，一个关键词都没命中）。
        // 此时**绝不能取第一个数字**——那是一道菜的单价。列了明细的小票，总金额 = 各行金额之和。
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
            return reviewed(ReceiptTotal(amountMinor: itemized.sumMinor, line: itemized.lastLine, keyword: "明细求和",
                                         confidence: medium ? .medium : .low, mismatch: !medium))
        }
        // 兜底二：连明细都认不出来，只能取"票面最大合理金额"。
        // 消费小票的总金额一定 ≥ 任何单项，故它是可靠上界；标注最低置信度请用户核对。
        if let largest {
            return ReceiptTotal(amountMinor: largest.amount, line: largest.line, keyword: "最大金额",
                                confidence: .low, mismatch: true)
        }
        return nil
    }

    /// 同一层级里**按关键字优先级**取，而不是"最后遇到的"。
    /// 小票上 应收/优惠/实收/收款/找零 常常全都在，取最后一个会拿到「找零」。
    static func better(_ current: (amount: Int64, line: String, keyword: String, priority: Int)?,
                          _ candidate: (amount: Int64, line: String, keyword: String, priority: Int))
        -> (amount: Int64, line: String, keyword: String, priority: Int) {
        guard let current else { return candidate }
        return candidate.priority < current.priority ? candidate : current
    }

    /// 关键字行上的金额。
    ///
    /// 行内没有正数时（真实小票常把总额单独排版：「应付金额」一行、大号数字另起一行），
    /// 跨行取值必须**有约束**，否则会抓到隔壁任意一行的数字：
    /// 实测设备上就因为"往后随便取一个数"把总额取成了 ¥7（会员价那一行）。
    /// 只允许两种跨行情形：
    ///   1. 邻近行（±2 行的窗口内）是**纯金额行**（不含文字）——版式上就是关键字下的独立金额；
    ///   2. 票面上**最大字号的那个金额**——总额几乎总是它，与关键字行是否相邻都成立。
    static func resolveAmount(
        keyword: String,
        line: String,
        index: Int,
        lines: [String],
        emphasis: (amount: Int64, line: String)?,
        ordered: (amount: Int64, sourceLine: String)? = nil
    ) -> (value: Int64, line: String)? {
        let tailText: String
        if let range = line.range(of: keyword, options: .caseInsensitive) {
            tailText = String(line[range.upperBound...])
        } else {
            tailText = line
        }
        if let best = parseAmounts(tailText).max() { return (best, line) }
        if let best = parseAmounts(line).max() { return (best, line) }
        // 情形 0（最可靠）：汇总区按顺序配对的结果——金额列整体偏移时，几何邻近必然配错
        if let ordered { return (ordered.amount, ordered.sourceLine) }

        // 行内**明确写了一个 0**（如「实付： 0.00」）→ 票面已经给了答案（全额抵扣/免单），
        // 不许再去邻行或"最大字号金额"那里借一个更大的数安到这一行上。
        // 真实踩到：券全额抵扣的票（应收 300 / 团购券 300 / 实付 0.00）在设备端带字高时，
        // 「实付 0.00」这一行去借了被强调的 300，于是界面上显示成"识别依据：实付 ¥300"且高置信——
        // 与票面写的 0 直接矛盾，还与"早先买券那笔"重复记账。
        //
        // 判据必须收在 **== 0** 而不是 **<= 0**：负数不是"票面给的答案"，而是**折扣列**
        // （真实烧烤店小票：「应付金额  -15.3」，隔壁列的会员价与标签被并成一行），
        // 这种行的金额要靠汇总区顺序配对去认，用 <= 0 会把它整行判死、连配对结果一起丢掉。
        if !parseAmountTokens(line).isEmpty, parseAmountTokens(line).allSatisfy({ $0 == 0 }) { return nil }

        // 情形 1：邻近的纯金额行
        let lower = max(0, index - 2)
        let upper = min(lines.count - 1, index + 2)
        if lower <= upper {
            for offset in lower...upper where offset != index {
                let candidate = lines[offset]
                guard candidate.rangeOfCharacter(from: .letters) == nil else { continue }
                if let best = parseAmounts(candidate).max() { return (best, candidate) }
            }
        }
        // 情形 2：最大字号金额
        if let emphasis { return (emphasis.amount, emphasis.line) }
        return nil
    }

    /// 字高强调：字号明显大于其他金额行的那个金额 = 总额。
    /// 阈值 1.35 倍中位字高——实测烧烤店小票总额行约为其他行的 2 倍以上；
    /// 门槛取保守值以免把"金额恰好排在标题行旁边"误判成总额。
    ///
    /// 只考虑**带小数点**的金额：实测「厅：二楼包间 客位：301-陆」的座位号 301
    /// 因为字号偏大被判成"最大字号金额"，进而让实付与合计"不一致"被误报警。
    /// 编号/座位号/时间残片都写成整数，而中文 POS 的价格一律两位小数。
    static func emphasizedAmount(in lines: [String], heights: [Double]) -> (amount: Int64, line: String)? {
        guard heights.count == lines.count, !heights.isEmpty else { return nil }
        var candidates: [(amount: Int64, line: String, height: Double)] = []
        for (index, line) in lines.enumerated() {
            guard hasDecimalAmount(line), let amount = parseAmounts(line).max() else { continue }
            candidates.append((amount, line, heights[index]))
        }
        guard candidates.count >= 3 else { return nil }
        let sortedHeights = candidates.map(\.height).sorted()
        let median = sortedHeights[sortedHeights.count / 2]
        guard median > 0 else { return nil }
        guard let top = candidates.max(by: { $0.height < $1.height }), top.height >= median * 1.35 else { return nil }
        return (top.amount, top.line)
    }

    /// 小票上的一条**商品明细**（阶段 2：结构化条目）。
    ///
    /// 用户需求原话：*"购物小票是对应不同分类的，比如零食、饮料这些食品类，
    /// 还会买杂物比如锅碗瓢盆、油盐酱醋、买菜，这些是要分类归集的。"*
    ///
    /// 所以明细不能只求和——得留下**品名**，否则没法判断它是零食还是锅碗瓢盆。
    public struct LineItem: Sendable, Equatable {
        /// 品名（已剥掉数量/单价/小计那些数字）。
        public let name: String
        /// 该条目的金额（minor units）。
        public let amountMinor: Int64
        /// 原始行（追溯用：识别错时要能看出是从哪行读来的）。
        public let rawLine: String

        public init(name: String, amountMinor: Int64, rawLine: String) {
            self.name = name
            self.amountMinor = amountMinor
            self.rawLine = rawLine
        }
    }

    /// 抽取结构化条目。**与 `itemizedSum` 用同一套判定**（复用 `lineItemCandidates`），
    /// 所以"条目合计"与"原求和"天然一致，不会出现两套口径各说各话。
    static func lineItems(in lines: [String]) -> [LineItem] {
        lineItemCandidates(in: lines).map { candidate in
            LineItem(
                name: lineItemName(candidate.text),
                amountMinor: candidate.amountMinor,
                rawLine: candidate.text
            )
        }
    }

    /// 从商品行里剥出**品名**。
    ///
    /// 中文小票的商品行形如：`可口可乐 500ml 3.50`、`锅铲 1 12.90`、
    /// `白菜 2.35`、`抽纸*2 19.80`、`可乐 2x3.50 7.00`。
    /// 数字是数量/规格/单价/小计，不作品名的一部分。
    static func lineItemName(_ line: String) -> String {
        var cleaned = line
        // 先去掉数量×单价整块（`2x3.50` / `2*3.50` / `2 X 3.50`）
        cleaned = cleaned.replacingOccurrences(
            of: "[0-9]+\\s*[xX×*]\\s*[0-9]+(?:\\.[0-9]+)?", with: " ", options: .regularExpression
        )
        // 去掉数字（含小数点与千分位）
        cleaned = cleaned.replacingOccurrences(
            of: "[0-9][0-9,]*\\.[0-9]{2}|[0-9]+", with: " ", options: .regularExpression
        )
        // 去掉规格单位。**拉丁单位要按词边界删**——否则「果汁」里的 g 会被误删（中文词被腰斩）。
        for unit in ["ml", "ML", "kg", "KG", "L", "g", "mg"] {
            cleaned = cleaned.replacingOccurrences(
                of: "\\b\(unit)\\b", with: " ", options: [.regularExpression, .caseInsensitive]
            )
        }
        for unit in ["克", "升", "毫升", "包", "袋", "盒", "瓶", "只", "个", "份", "斤"] {
            cleaned = cleaned.replacingOccurrences(of: unit, with: " ")
        }
        cleaned = cleaned.replacingOccurrences(of: "¥", with: " ")
        cleaned = cleaned.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        return cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 规格量：`500ml`、`2x3.50`、`1.5kg`、`500 克`……它们**不是金额**。
    ///
    /// 必须在"数一数这行有几个数字"**之前**剥掉，否则：
    ///   · `可口可乐 500ml 3.50` 有两个数字 → 被"行内恰好一个数字"拒掉（实测踩到）；
    ///   · `可乐 2x3.50 7.00` 有三个数字 → 同样被拒，整票明细为空、拆分只能退回单一分类。
    static let specificationPatterns = [
        "[0-9]+(?:\\.[0-9]+)?\\s*[xX×*]\\s*[0-9]+(?:\\.[0-9]+)?",   // 2x3.50
        "[0-9]+(?:\\.[0-9]+)?\\s*(?:ml|mL|ML|kg|KG|g|L|mg|克|千克|斤|升|毫升|包|袋|盒|瓶|只|个|份)",
    ]

    /// 剥掉规格量后剩下的文本（金额就在里面）。
    static func strippingSpecifications(_ line: String) -> String {
        var cleaned = line
        for pattern in specificationPatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return cleaned
    }

    /// 商品行的金额：取**剥掉规格量之后**的那个金额。
    ///
    /// 返回 nil = 这行不像商品行（数字太多太杂，无法确定哪个是金额）。
    /// `可乐 2x3.50 7.00` → 7.00；`可口可乐 500ml 3.50` → 3.50。
    static func itemAmountMinor(in line: String) -> Int64? {
        let tokens = parseAmountTokens(strippingSpecifications(line))
        guard tokens.count == 1, let amount = tokens.first, amount > 0 else { return nil }
        return amount
    }

    /// 「像商品行」的行 + 其金额。`itemizedSum` 与 `lineItems` 共用这一处判定。
    static func lineItemCandidates(in lines: [String]) -> [(text: String, amountMinor: Int64)] {
        let exclude = paidKeywords + sumKeywords + subtotalKeywords + referenceKeywords
            + ["优惠", "折扣", "减免", "抹零", "折后", "找零", "账单", "单号", "订单", "电话", "会员", "桌号", "时间", "日期"]
        func isExcluded(_ line: String) -> Bool {
            let lower = line.lowercased()
            return exclude.contains { lower.contains($0.lowercased()) }
        }
        var candidates: [(text: String, amountMinor: Int64)] = []
        var pendingName: String?
        for line in lines {
            if isExcluded(line) { pendingName = nil; continue }
            let letters = line.rangeOfCharacter(from: .letters) != nil
            let tokens = parseAmountTokens(line)
            // 只有名字、没有金额的行 → 待配对
            if letters, tokens.isEmpty {
                pendingName = line
                continue
            }
            if letters == false, tokens.count == 1, tokens[0] > 0, hasDecimalAmount(line),
               let name = pendingName, name.rangeOfCharacter(from: .letters) != nil {
                candidates.append((name + "  " + line, tokens[0]))
                pendingName = nil
                continue
            }
            pendingName = nil
            // 商品行必须带文字说明（纯数字行多半是编号/数量）
            guard letters else { continue }
            // 规格量（`500ml` / `2x3.50`）先剥掉再定金额：否则这类行会被"多个数字"整个拒掉，
            // 于是这类小票的明细一条都读不出来。
            let amountLine = strippingSpecifications(line)
            if amountLine != line {
                guard let amount = itemAmountMinor(in: line) else { continue }
                candidates.append((line, amount))
                continue
            }
            guard tokens.count == 1, tokens[0] > 0 else { continue }
            guard hasDecimalAmount(line) else { continue }
            candidates.append((line, tokens[0]))
        }
        return candidates
    }

    /// 明细行金额求和。识别"像商品行"的行，四条判定缺一不可。
    ///
    /// 为什么这么严：真实小票的失败正是"把非商品行当成钱加进去"。
    /// 实测芙蓉堂小票（六列表格，OCR 逐行结果见回归测试），旧判定把这三类都算成了商品：
    ///   厅： 二楼包间 客位：301-陆      → **客位号 301** 被当成 ¥301.00
    ///   服务员： … 上午11:19:3€        → 时间残片 3 被当成 ¥3.00
    ///   品项發： 697.00 最低消费补齐：0.00 → **总额行** 697 被当成一道菜
    /// 三者相加得 ¥1006——比票面最大金额（697）还大，显然荒谬。
    ///
    /// 四条判定：
    ///   1. 含文字说明（纯数字行多半是编号/数量）；
    ///   2. 行内**恰好一个**数字（含 0 与负数一起数）——汇总行"品项费 697.00 最低消费补齐 0.00"有两个；
    ///   3. 该数字**带小数点**（中文 POS 的价格一律两位小数）——客位号 301、时间残片 3 都不带；
    ///   4. 不是合计/支付/优惠行（parseAmounts 只取正数，优惠行会把钱加反）。
    static func itemizedSum(in lines: [String]) -> (sumMinor: Int64, lineCount: Int, lastLine: String) {
        let candidates = lineItemCandidates(in: lines)
        return (candidates.reduce(0) { $0 + $1.amountMinor }, candidates.count, candidates.last?.text ?? "")
    }

    /// 行内是否存在**带小数点**的金额。用于把编号/时间残片挡在商品行之外
    /// （「客位：301-陆」的 301、「上午 11:19」的 3 都不带小数点）。
    static func hasDecimalAmount(_ text: String) -> Bool {
        var cleaned = text.replacingOccurrences(of: ",", with: "")
        for pattern in dateTimePatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        return cleaned.range(of: "\\d+\\.\\d{1,2}", options: .regularExpression) != nil
    }

    /// 汇总区块的「实收」推算——**标签丢失时的兜底**。
    ///
    /// 真实场景（用户实测的芙蓉堂小票，原图可复现）：Vision 把底部汇总区的标签
    /// 「应收 / 优惠 / 实收 / 收款 / 找零」**一个都没读出来**，只剩 5 个裸数字：
    ///   697.00 / 88.00 / 609.00 / 0.00 / -609.00
    /// 关键词层因此全线失效（关键词一个都不在），于是落入"明细求和"给出 ¥1006。
    ///
    /// 但这列数字本身带着很强的结构：中文 POS 的汇总区顺序固定为
    ///   应收 − 优惠 = 实收，且 找零 = 收款 − 实收。
    /// 于是"头两个正数之差恰好等于这列里的另一个数"就能把实收认出来（697 − 88 = 609）。
    /// **完全不依赖任何一行文字**，所以标签读不出来也成立。
    ///
    /// 触发条件刻意收得很紧（避免把"竖排的几道菜单价"误认成汇总区）：
    /// 必须是**末尾一整段纯数字行**（每行恰好一个数、不含任何文字）、至少 3 个、
    /// 且头两个正数满足 应收 > 优惠 > 0 与 应收 − 优惠 真的出现在这列里。
    static func summaryBlockNet(in lines: [String]) -> (amount: Int64, line: String, gross: Int64, discount: Int64)? {
        var runs: [[(text: String, value: Int64)]] = []
        var current: [(text: String, value: Int64)] = []
        for line in lines {
            let hasLetters = line.rangeOfCharacter(from: .letters) != nil
            let tokens = hasLetters ? [] : parseAmountTokens(line)
            if !hasLetters, tokens.count == 1 {
                current.append((line, tokens[0]))
            } else {
                if !current.isEmpty { runs.append(current) }
                current = []
            }
        }
        if !current.isEmpty { runs.append(current) }
        // 取**最后一段**：票尾可能有页脚文字行（收款员/地址），但它们不会成为数字段
        guard let block = runs.last, block.count >= 3 else { return nil }

        let values = block.map(\.value)
        let gross = values[0], discount = values[1]
        guard gross > 0, discount > 0, gross > discount else { return nil }
        let net = gross - discount
        guard values.dropFirst(2).contains(net) else { return nil }
        return (net, block.map(\.text).joined(separator: " / "), gross, discount)
    }


    /// **参考性数字**（不是本单的消费）：原单/余额/卡内/押金/定金/预存/储值。
    ///
    /// 为什么必须单独拎出来（真实踩到两处）：
    ///   ① 它们会把"票面最大金额"抬得离谱，于是"实付小得可疑"的护栏误伤合法金额——
    ///      实测「原单 200.00 / 补差价 20.00 / 实收 20.00」里，20 只因 200/5=40 而被判"量级不可能"丢弃；
    ///   ② 它们会被当成商品加进明细求和——实测「卡内余额 500.00」被当成消费，
    ///      一张 128 元的卡扣单被算成 ¥756。
    static let referenceKeywords = ["原单", "余额", "卡内", "押金", "定金", "预存", "储值", "上单", "累计消费"]
    static func isReferenceLine(_ line: String) -> Bool {
        referenceKeywords.contains { line.contains($0) }
    }

    /// 票面最大合理金额（排除日期时间与订单号/手机号）——总金额的可靠上界估计。
    static func maxPlausibleAmount(in lines: [String]) -> (amount: Int64, line: String)? {
        var best: (amount: Int64, line: String)?
        for line in lines where !isReferenceLine(line) {
            for amount in parseAmounts(line) where best == nil || amount > best!.amount {
                best = (amount, line)
            }
        }
        return best
    }

    /// 日期/时间片段（先删掉再解析金额，否则 2026 / 09 / 22 会被当成三笔金额）。
    static let dateTimePatterns = [
        "\\d{4}\\s*[-/.年]\\s*\\d{1,2}\\s*[-/.月]\\s*\\d{1,2}\\s*日?",
        "\\d{1,2}\\s*:\\s*\\d{2}(?:\\s*:\\s*\\d{2})?",
        "\\d{4}\\s*年",
    ]

    /// 数字后面最近的**非空白**字符（用于判断单位/门牌，如 "660 号"）。
    static func nextNonSpaceCharacter(in text: String, after index: String.Index) -> Character? {
        var cursor = index
        while cursor < text.endIndex {
            let character = text[cursor]
            if character == " " { cursor = text.index(after: cursor); continue }
            return character
        }
        return nil
    }

    /// 数字前面最近的**非空白**字符（用于判断是否紧贴字母，如 "llllll1111" / "第1次"）。
    static func previousNonSpaceCharacter(in text: String, before index: String.Index) -> Character? {
        var cursor = index
        while cursor > text.startIndex {
            cursor = text.index(before: cursor)
            let character = text[cursor]
            if character == " " { return nil }        // 空格隔开 → 与前面的词无关
            return character
        }
        return nil
    }

    /// 金额 token 的正则（**static 编译一次**）：OCR 每张小票都要跑
    /// parseAmountTokens + parseAmounts，原先各自在函数体内编译一遍。
    private static let signedAmountRegex = try? NSRegularExpression(
        pattern: "(?<![\\d.])[\\-−－﹣]?\\d+(?:\\.\\d{1,2})?"
    )
    private static let plainAmountRegex = try? NSRegularExpression(
        pattern: "(?<![\\d.])\\d+(?:\\.\\d{1,2})?"
    )

    /// 原始数字序列（**含负号与零**，已剔除日期/单号/门牌号）。
    ///
    /// 只用于"标签列 ↔ 金额列"的顺序对齐：流水号对齐需要完整序列，
    /// 而 parseAmounts 出于取金额的目的会剔除零和负数，那会让序列长度对不上。
    static func parseAmountTokens(_ text: String) -> [Int64] {
        var cleaned = text.replacingOccurrences(of: ",", with: "")
        for pattern in dateTimePatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        var results: [Int64] = []
        guard let regex = signedAmountRegex else { return [] }
        let characters = Array(cleaned)
        for match in regex.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
            guard let range = Range(match.range, in: cleaned) else { continue }
            let raw = String(cleaned[range])
            let hasDecimal = raw.contains(".")
            let digitsOnly = raw.hasPrefix("-") || raw.hasPrefix("−") || raw.hasPrefix("－") || raw.hasPrefix("﹣")
                ? String(raw.dropFirst()) : raw
            if !hasDecimal && digitsOnly.count >= 5 { continue }
            if digitsOnly.count > 1 && digitsOnly.hasPrefix("0") && !hasDecimal { continue }   // 008-安相相：打印人工号
            if !hasDecimal, let previous = previousNonSpaceCharacter(in: cleaned, before: range.lowerBound),
               previous.isLetter { continue }
            let lowerBound = cleaned.distance(from: cleaned.startIndex, to: range.lowerBound)
            if !hasDecimal, range.upperBound < cleaned.endIndex,
               "号路街室楼层栋幢".contains(cleaned[range.upperBound]) { continue }
            // 减号必须紧贴数字（否则是区间符号/破折号）
            if lowerBound > 0 {
                let previous = characters[lowerBound - 1]
                if previous == "-" || previous == "−" || previous == "－" || previous == "﹣" { continue }
            }
            guard let value = Double(raw) else { continue }
            // 不加保护时，OCR 把长编号读成"带小数的 17 位以上数字" → `Int64` trap → 崩溃。
            // 统一走 `YuanConversion`（元 → 分的唯一实现，非法值返回 nil）。
            guard let minor = YuanConversion.minorUnits(fromYuan: value) else { continue }
            results.append(minor)
        }
        return results
    }

    /// 行内金额解析（元 → 分）。
    ///
    /// 三条排除规则，都是真实小票上踩出来的：
    ///  1. 日期时间整段剔除（`2026/09/22 19:46:47` 会产出 2026 / 9 / 22 / 19 / 46 / 47 六个假金额）；
    ///  2. 负号开头的数字是优惠/折扣/抹零，**不是**消费额——旧实现连负号一起丢掉，
    ///     于是"会员价 -15.3"变成了 15.30，还会被当成候选总额（真实烧烤店小票正是这样错的）；
    ///  3. 无小数点且 ≥5 位的数字串是订单号/手机号/流水号。
    static func parseAmounts(_ text: String) -> [Int64] {
        var cleaned = text.replacingOccurrences(of: ",", with: "")
        for pattern in dateTimePatterns {
            cleaned = cleaned.replacingOccurrences(of: pattern, with: " ", options: .regularExpression)
        }
        var results: [Int64] = []
        guard let regex = plainAmountRegex else { return [] }
        let characters = Array(cleaned)
        for match in regex.matches(in: cleaned, range: NSRange(cleaned.startIndex..., in: cleaned)) {
            guard let range = Range(match.range, in: cleaned) else { continue }
            let raw = String(cleaned[range])
            let hasDecimal = raw.contains(".")
            if !hasDecimal && raw.count >= 5 { continue }
            // 前导零的整数是编号（"008-安相相" 打印人工号），不是金额
            if !hasDecimal && raw.count > 1 && raw.hasPrefix("0") { continue }
            // 紧贴字母的**无小数点**整数是编号/次数，不是金额：
            // "llllll1111"（分隔线被读成字母）→ 1111、"第1次打印"→1、"YY000102"→000102。
            // 带小数点的金额（"例138.00"）不受影响——这是区分"编号"与"金额"的关键。
            if !hasDecimal, let previous = previousNonSpaceCharacter(in: cleaned, before: range.lowerBound),
               previous.isLetter { continue }
            // 门牌号/路名/楼层：地址里的数字不是金额（实测"东长安街660号"被当成 ¥660）
            if !hasDecimal, let next = nextNonSpaceCharacter(in: cleaned, after: range.upperBound),
               "号路街室楼层栋幢座馆弄巷".contains(next) { continue }
            // 负号检测：紧邻数字左侧的字符是减号（含全角）即为折扣，不计入
            let lowerBound = cleaned.distance(from: cleaned.startIndex, to: range.lowerBound)
            if lowerBound > 0 {
                let previous = characters[lowerBound - 1]
                if previous == "-" || previous == "−" || previous == "－" || previous == "﹣" { continue }
            }
            guard let value = Double(raw) else { continue }
            guard let minor = YuanConversion.minorUnits(fromYuan: value) else { continue }
            if minor > 0 { results.append(minor) }
        }
        return results
    }

    /// 汇总区「算术自洽」认实收：**连标签被读错也能认出来**。
    ///
    /// 真实场景：标签「实收」被 OCR 读成「实枚」，关键词层于是全线落空，
    /// 只能退回「应收」——给出的是**折扣前**的 697，而不是实际付出的 609。
    /// 但汇总区那几个数字之间的关系是**版式给的、不依赖文字**：
    /// 应收 − 优惠 = 实收；刷卡时 找零 = 收款 − 实收（负数，绝对值恰是实收）。
    /// 所以可以在汇总区的数字集合里找"a − b 恰好等于集合里另一个数"的那一对。
    ///
    /// 打分（越低越优先的偏移搜索不同，这里越高越可信）：
    ///   +3 存在 −net（找零佐证，最强）；+2 a 是区里最大正数（应收）；+1 折扣小于实收。
    /// 低于 3 分不认——宁可退回常规层级，也不编造一个数。
    static func netFromSummaryValues(_ values: [Int64]) -> (amount: Int64, gross: Int64, discount: Int64)? {
        let positives = values.filter { $0 > 0 }
        guard positives.count >= 2, let largest = positives.max() else { return nil }
        var best: (amount: Int64, gross: Int64, discount: Int64, score: Int)?
        for gross in positives {
            for discount in positives where discount < gross {
                let net = gross - discount
                guard net > 0, values.contains(net) else { continue }
                var score = 0
                if values.contains(-net) { score += 3 }
                if gross == largest { score += 2 }
                if net * 2 > gross { score += 1 }
                if let current = best {
                    if score > current.score || (score == current.score && net > current.amount) {
                        best = (net, gross, discount, score)
                    }
                } else {
                    best = (net, gross, discount, score)
                }
            }
        }
        guard let best, best.score >= 3 else { return nil }
        return (best.amount, best.gross, best.discount)
    }

    /// 汇总区的数字集合 → 实收（含依据原文，供界面展示）。
    static func summaryRegionNet(in lines: [String]) -> (amount: Int64, gross: Int64, discount: Int64, evidence: String)? {
        guard let region = summaryRegion(in: lines) else { return nil }
        var values: [Int64] = []
        var texts: [String] = []
        for index in region {
            guard let token = parseAmountTokens(lines[index]).last else { continue }
            values.append(token)
            texts.append(lines[index])
        }
        guard let net = netFromSummaryValues(values) else { return nil }
        return (net.amount, net.gross, net.discount, texts.joined(separator: " / "))
    }

    /// 汇总区里「标签行」与「纯金额行」按顺序配对。
    ///
    /// 为什么需要：真实小票的标签列与金额列常常是**两段独立的打印序列**，
    /// 金额整列相对标签偏移可达一个行距。实测这张餐厅票（4032×3024）：
    ///   标签 midY: 赠送优惠 0.3437 / 应收 0.3103 / 优惠 0.2871 / 实收 0.2666 / 收款 0.2463 / 找零 0.2251
    ///   金额 midY:           88.00 0.3625 / 697.00 0.3297 / 88.00 0.3081 / 609.00 0.2844 / 0.00 0.2664 / -609.00 0.2450
    /// 六行稳定偏移 ≈ 0.0195，而行距就是 0.0205——于是"最近的金额"永远配到上一行，
    /// 「实收」会取到「收款」的 0.00。**几何邻近在这里从原理上就是错的**，
    /// 必须把两列各当成一条序列、按顺序配对（第 i 个标签 ↔ 第 i 个金额）。
    ///
    /// 只在"区块内标签数比金额数多 1"时跳过首个标签——多出来的是区块标题（如「优惠信息」）。
    static let summaryLabelCues = ["应收", "实收", "实付", "应付", "已付", "收款", "找零",
                                   "合计", "总计", "小计", "优惠", "服务费", "品项", "抹零", "折扣"]

    /// 汇总区的强标签。**顺序即语义优先级**（"赠送优惠"里第一个能命中的是「优惠」）。
    static let summaryStrongLabels = ["应收", "实收", "实付", "应付", "已付", "合计", "总计",
                                      "找零", "收款", "小计", "优惠"]

    /// 汇总区（票尾那一段「应收 / 优惠 / 实收 / 收款 / 找零」）在 `lines` 里的行号区间。
    ///
    /// 为什么不能沿用"第一个强标签 → 最后一个强标签"：票面**中部**也有强标签——
    /// 表头里的「小计」。百度 OCR 的真实输出里（88 行）「小计」在第 22 行、汇总区在末尾，
    /// 于是旧的区间跨了 60 多行，金额序列被二十几个菜品价污染，偏移搜索彻底失效
    /// （实测实收一个值都没配上，最后退回"明细求和"给出 ¥407）。
    ///
    /// 现在从票尾往回扫：允许中间夹少量非标签行（金额单独成行、分隔线、页脚文字），
    /// 一旦**连续超过 `maxGap` 行**都不是标签就认为已离开汇总区。
    /// 第一个标签之前的页脚允许更长（票尾常有收款员/电话/地址好几行），
    /// 否则「找零：」后面跟着 6 行地址就永远找不到汇总区。
    static func summaryRegion(in lines: [String], maxGap: Int = 4, maxLength: Int = 18) -> [Int]? {
        func isLabel(_ line: String) -> Bool {
            summaryStrongLabels.contains { line.contains($0) }
        }
        var collected: [Int] = []
        var gap = 0
        var sawLabel = false
        var index = lines.count - 1
        while index >= 0 {
            if isLabel(lines[index]) {
                sawLabel = true
                gap = 0
                collected.append(index)
            } else {
                gap += 1
                if sawLabel, gap > maxGap { break }
                guard collected.count < maxLength else { break }
                collected.append(index)
            }
            index -= 1
        }
        guard sawLabel else { return nil }
        // 至少要有两个强标签才成"汇总区"（只有一个「小计」的区间是表头，不是汇总区）
        let labelCount = collected.filter { isLabel(lines[$0]) }.count
        guard labelCount >= 2 else { return nil }
        // 刻意**不裁剪**开头那几行：金额列可能整体领先标签列，于是第一行标签的金额
        // 落在区间外——裁掉它就再也验不出「应收 − 优惠 = 实收」了。偏移搜索会处理这个方向。
        return collected.reversed()
    }

    static func orderedSummaryPairs(in lines: [String]) -> [Int: (amount: Int64, sourceLine: String)] {
        // 区间必须落在**票尾的汇总区**，不能从票面中部的「小计」开始（见 summaryRegion 的注释）
        guard let region = summaryRegion(in: lines) else { return [:] }
        let strong = summaryStrongLabels

        // 两条独立序列：标签序列（含汇总字样）与金额序列（含数字）。
        // 注意两者**可以落在同一行**（本票的标签行已与错位的金额并在一起），
        // 所以不能要求"金额行不含文字"。
        var labelSeq: [(row: Int, key: String)] = []
        var amountSeq: [(row: Int, amount: Int64, line: String)] = []
        for index in region {
            let line = lines[index]
            if let key = strong.first(where: { line.contains($0) }) {
                labelSeq.append((index, key))
            }
            if let amount = parseAmountTokens(line).last {
                amountSeq.append((index, amount, line))
            }
        }
        guard amountSeq.count >= 3, labelSeq.count >= 3 else { return [:] }

        // 偏移搜索：金额列整体错位一个行距时，"最近的行"必然配错，而**算术自洽**能分辨。
        // 例：应收 697 − 优惠 88 = 实收 609 自洽；若配成 应收 88 / 优惠 609 / 实收 0 则荒谬。
        //
        // 偏移方向**两个都要试**：这张真实小票的金额列在纸上比标签列**高一整行**
        // （裁图与百度坐标都确认过：`实收：` 那一行旁边印的是 0.00），于是正确的配对是
        // "金额领先标签一个位置"（shift = +1）；而把标签/金额并作一行的 OCR 输出则是 shift = 0。
        // 旧范围只覆盖 0...2，遇到前者就必然全错。
        var best: (score: Int, coverage: Int, absShift: Int, pairs: [Int: (amount: Int64, sourceLine: String)])?
        for shift in -2...3 {
            var pairs: [Int: (amount: Int64, sourceLine: String)] = [:]
            var keyed: [String: Int64] = [:]
            for k in 0..<amountSeq.count {
                let labelIndex = k + shift
                guard labelIndex >= 0 else { continue }
                guard labelIndex < labelSeq.count else { break }
                let label = labelSeq[labelIndex]
                let amount = amountSeq[k]
                keyed[label.key] = amount.amount
                if amount.amount > 0 {
                    pairs[label.row] = (amount.amount, amount.line)
                }
            }
            var score = 0
            if keyed["实收"] == nil && keyed["实付"] == nil && keyed["应收"] == nil && keyed["合计"] == nil {
                score += 3                       // 一个强字段都没配上 → 这个偏移没意义
            }
            if let paid = keyed["实收"] ?? keyed["实付"], paid <= 0 { score += 2 }
            if let due = keyed["应收"] ?? keyed["合计"], let paid = keyed["实收"], due < paid { score += 2 }
            if let due = keyed["应收"] ?? keyed["合计"], due <= 0 { score += 2 }
            if let due = keyed["应收"] ?? keyed["合计"], let discount = keyed["优惠"], let paid = keyed["实收"] {
                let tolerance = max(100, due / 100)
                if abs(due - discount - paid) > tolerance { score += 2 }
            }
            // 平手时先看"配上了几个核心字段"（配得越多越可信），再看偏移是否最小（最自然）
            let coverage = ["应收", "实收", "实付", "应付", "已付", "合计", "总计"]
                .filter { keyed[$0] != nil }.count
            let candidate = (score, -coverage, abs(shift), pairs)
            if let current = best {
                if candidate.0 < current.score
                    || (candidate.0 == current.score && candidate.1 < current.coverage)
                    || (candidate.0 == current.score && candidate.1 == current.coverage && candidate.2 < current.absShift) {
                    best = candidate
                }
            } else {
                best = candidate
            }
        }
        guard let best, best.pairs.isEmpty == false else { return [:] }
        // 分区标题（「优惠信息」）没有金额，不该被当成实收的依据
        return best.pairs
    }

    /// 诊断：顺序配对的结果快照（定位"配对为何没生效/配错"）。
    public static func orderedPairDebug(in lines: [String]) -> String {
        let pairs = orderedSummaryPairs(in: lines)
        let detail = pairs.sorted { $0.key < $1.key }
            .map { "行\($0.key)=\($0.value.amount)分" }
            .joined(separator: " ")
        return "配对 \(pairs.count) 项: \(detail)"
    }

    /// 繁简归一（只覆盖小票上真正会出现的那批字）。
    ///
    /// 为什么需要：OCR 会输出**繁简混排**——实测本票的「预結单」是"简+繁+简"，
    /// 穷举变体不可靠。匹配噪声词前先归一，两边都过一遍。
    static let traditionalToSimplified: [Character: Character] = [
        "結": "结", "單": "单", "帳": "账", "賬": "账", "點": "点", "銷": "销",
        "員": "员", "間": "间", "廳": "厅", "臺": "台", "電": "电", "話": "话",
        "時": "时", "預": "预", "務": "务", "廂": "厢", "區": "区", "賣": "卖",
        "營": "营", "業": "业", "發": "发", "票": "票", "號": "号", "樓": "楼",
        "開": "开", "關": "关", "費": "费", "額": "额", "總": "总", "計": "计",
        "優": "优", "惠": "惠", "贈": "赠", "送": "送", "現": "现", "銀": "银",
        "網": "网", "飲": "饮", "鋪": "铺",
    ]

    static func normalizedForMatching(_ text: String) -> String {
        String(text.map { traditionalToSimplified[$0] ?? $0 })
    }

    /// 票面类型：决定读不出店名时该回退成什么。
    public enum ReceiptKind: String, Sendable {
        case dining      // 餐饮（餐厅/烧烤/快餐…）
        case retail      // 零售（超市/便利店…）
        case unknown

        /// 读不出店名时的兜底名。**绝不用菜名充数**——那会把明细行当成商户，
        /// 用户看到「红烧薄魚」这种菜名当商户只会困惑，而且分类也会跟着错。
        public var fallbackMerchantName: String {
            switch self {
            case .dining: return "餐厅"
            case .retail: return "商店"
            case .unknown: return "商户"
            }
        }
    }

    static let diningCues = ["菜", "餐", "烤", "串", "米饭", "汤", "锅", "粉", "面", "茶", "饮",
                             "酒", "瓶", "份", "桌", "厅", "免辣", "微辣", "招牌", "小炒", "火锅", "烧烤"]
    static let retailCues = ["超市", "便利店", "商店", "商场", "百货", "生鲜", "药房", "药店"]

    /// 从小票内容判断票面类型（只作兜底命名与分类用，不参与金额计算）。
    public static func receiptKind(in lines: [String]) -> ReceiptKind {
        let joined = lines.joined()
        if retailCues.contains(where: { joined.contains($0) }) { return .retail }
        var hits = 0
        for cue in diningCues where joined.contains(cue) { hits += 1 }
        return hits >= 2 ? .dining : .unknown
    }

    /// 商户名：**只从票头取**。
    ///
    /// 为什么只在票头取：餐厅小票的中部全是"菜品名 + 单价"的明细行，
    /// 真实踩过——整段文本解析会把「红烧薄魚」（一道菜）当成商户名。
    /// 票头（前几行）才是店名所在，而且店名通常字最大，用行高辅助判断。
    ///
    /// 读不出来就返回 nil，由调用方回退为类型兜底名（餐厅/商店/商户）。
    public static func merchantCandidate(in lines: [String], heights: [Double] = []) -> String? {
        let noise = ["单号", "订单", "时间", "日期", "电话", "手机", "收银", "操作员", "欢迎",
                     "谢谢", "光临", "小票", "会员", "备注", "桌号", "人数", "地址", "发票",
                     "合计", "总计", "小计", "应付", "实付", "找零",
                     "预结", "结单", "结账", "账单", "点单", "销售单", "菜单", "服务员", "打印",
                     "包间", "包厢", "大厅", "堂食", "外卖", "台号", "区域"]
        // 票头窗口 = **第一条出现金额的行之前**的所有行。
        // 小票的版式就是"票头在上、明细表在下"，所以这个边界比"取前 N 行"可靠得多：
        // 实测用固定 6 行会把第 5 行的一道菜名（純烤。鲜切牛肉）也纳入票头。
        let firstAmountLine = lines.firstIndex { !parseAmounts($0).isEmpty } ?? lines.count
        let window = Array(lines.prefix(min(firstAmountLine, 8)))
        var candidates: [(text: String, height: Double)] = []
        for (index, line) in window.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let normalized = Self.normalizedForMatching(trimmed)
            if noise.contains(where: { normalized.contains(Self.normalizedForMatching($0)) }) { continue }
            // 编号/流水号不是店名。真实照片踩到：票头（店名）那行没被读出来，
            // 窗口里只剩「NO： YY000102-260514-0003」，于是整张待确认卡的商户名
            // 变成了一串订单号。宁可回退成「餐厅」并如实说明，也不能填个假名字。
            if Self.looksLikeIdentifier(trimmed) { continue }
            // 含金额的行基本是明细/汇总行，不是店名
            if !parseAmounts(trimmed).isEmpty { continue }
            // 必须主要是文字，且不像"4人""第3桌"这类计数行
            let letters = trimmed.filter { $0.isLetter }
            guard letters.count >= 2 else { continue }
            if trimmed.contains("人") && trimmed.count <= 3 { continue }
            if trimmed.contains("桌") { continue }
            let height = index < heights.count ? heights[index] : 0
            candidates.append((trimmed, height))
        }
        guard !candidates.isEmpty else { return nil }
        // 店名通常字最大；字高信息缺失时退回第一行
        if candidates.contains(where: { $0.height > 0 }) {
            return candidates.max { $0.height < $1.height }?.text
        }
        return candidates.first?.text
    }

    /// 像编号/流水号的行——它们不是店名。
    /// 三条判据都来自真实小票：票头的店名行常常没被读出来，窗口里就只剩编号行，
    /// 一旦被当成店名，用户看到的待确认卡标题就是一串订单号。
    static func looksLikeIdentifier(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        // ① 4 位以上连续数字：订单号/流水号/电话/门牌号
        if trimmed.range(of: "\\d{4,}", options: .regularExpression) != nil { return true }
        // ② 「NO:」「No.」「#」这类编号前缀
        let lower = trimmed.lowercased()
        if lower.hasPrefix("no:") || lower.hasPrefix("no.") || lower.hasPrefix("no ") || lower.hasPrefix("#") {
            return true
        }
        // ③ 字母以 ASCII 为主**且带数字** → 代号/英文编号（纯英文店名不含数字，仍可用）
        let letters = trimmed.filter { $0.isLetter }
        if !letters.isEmpty, letters.filter(\.isASCII).count * 2 > letters.count,
           trimmed.contains(where: \.isNumber) {
            return true
        }
        return false
    }

    /// 票面上的**金额候选**（金额 + 出处行），供用户核对"我们读到了哪些数"。
    ///
    /// 为什么不做"菜品名 + 金额"的行项列表：真实餐厅长票是多列表格，
    /// 菜品名、单价、数量、小计分处不同高度，OCR 逐行拼出来的是列混在一起的碎片
    /// （实测："冰排 .. 280"、"-冷员价 1800"）。把它包装成"明细"只会误导用户——
    /// 宁可如实呈现"票面上出现过这些金额"，让用户自己对照。
    /// 结构化的行项要等 LLM 判读层（能理解版面语义），且每个金额同样要过数字防火墙。
    public static func amountCandidates(in lines: [String]) -> [ReceiptAmountCandidate] {
        var seen = Set<Int64>()
        var result: [ReceiptAmountCandidate] = []
        for line in lines {
            guard let amount = parseAmounts(line).max() else { continue }
            guard seen.insert(amount).inserted else { continue }
            result.append(ReceiptAmountCandidate(amountMinor: amount, sourceLine: line))
        }
        return result.sorted { $0.amountMinor > $1.amountMinor }
    }

    public struct ReceiptAmountCandidate: Sendable, Equatable {
        public let amountMinor: Int64
        /// 该金额出现的原始行（用户核对时最有用的信息）。
        public let sourceLine: String
    }

    /// 兼容旧调用：返回金额依据行（优先实付/合计，其次小计）。
    public static func likelyTotalLine(in lines: [String]) -> String? {
        extractTotal(in: lines)?.line
    }
}
