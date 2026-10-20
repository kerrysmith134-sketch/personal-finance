import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers

/// 小票图片的**有界化**：把任意来源的图片规整成尺寸/体积可控的 JPEG，或做展示用降采样。
///
/// ## 为什么需要
///
/// 用户从相册选的小票图可能是 4800 万像素的 HEIC。原图会被**三处**各自整图解码：
///   1. 本机 Vision OCR（`ReceiptOCR.recognize` 已自带降采样，这一处是安全的）；
///   2. 云端 OCR 上传（`ReceiptTextSource` 直接发原始 bytes —— 体积与上传耗时都不可控）；
///   3. 详情页展示（`UIImage(contentsOfFile:)` **整图解码**，一张图就能把内存顶到 OOM）。
/// 前两处还可以靠"慢一点"掩盖，第三处是**真实的崩溃风险**（在大图 + 低内存设备上）。
///
/// 所以统一在这里做两件事：
///   · `boundedJPEG`：OCR 与上传共用一份"有界"的 JPEG（默认最长边 2400px）；
///   · `downsampledCGImage`：展示用，直接按目标尺寸解码（不经过整图）。
///
/// 两个 API 失败时都返回 nil —— 调用方**回落原图/原路径**，绝不因为"规整"把功能弄挂。
public enum ReceiptImageNormalizer {
    /// OCR / 上传用的有界 JPEG。`maxPixel` 是**最长边**上限。
    public static func boundedJPEG(_ data: Data, maxPixel: Int = 2_400, quality: Double = 0.85) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = thumbnail(source: source, maxPixel: maxPixel) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: quality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// 展示用的降采样图（详情页用它，避免 `UIImage(contentsOfFile:)` 整图解码）。
    public static func downsampledCGImage(contentsOf url: URL, maxPixel: Int = 1_600) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return thumbnail(source: source, maxPixel: maxPixel)
    }

    /// 统一的缩略图生成（`Always` + `Transform`：保证按 EXIF 方向摆正，且真的缩小）。
    private static func thumbnail(source: CGImageSource, maxPixel: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
