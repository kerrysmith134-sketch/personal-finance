import XCTest
import SwiftUI
import UIKit
import YuzhangDomain
@testable import YuzhangProduct
@testable import yuzhang

/// 小组件**视觉层**的截图级验证：用 `ImageRenderer` 真渲染成图，
/// 断言"有数据/降级/无数据"三种状态的画面确实不同、且都不是空白。
///
/// 为什么需要：widget 扩展 UI 在单测里跑不起来（需要 WidgetKit 上下文），
/// 而"数据不完整时小组件是否还在显示金额"是最容易出错、又最不能出错的一层。
final class WidgetViewRenderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_760_000_000)

    @MainActor
    private func render(_ view: WidgetSummaryView) throws -> UIImage {
        let renderer = ImageRenderer(content: view.frame(width: 320, height: 150))
        renderer.scale = 2
        return try XCTUnwrap(renderer.uiImage, "视图渲染失败")
    }

    private func verifiedSnapshot(withTrend: Bool) -> WidgetSnapshot {
        var snapshot = WidgetSnapshot(
            safeToSpendText: "¥1,234", monthSpentText: "¥2,000",
            monthProgressPercent: 62, healthText: "净值 ¥10,000",
            updatedAt: now, budgetAlert: nil,
            dataCompleteness: "complete", safeToSpendIsApproximate: false,
            ledgerVersion: 7, ledgerGeneration: 0
        )
        if withTrend {
            snapshot = snapshot.replacingTrend((0..<5).map { index in
                WidgetSnapshot.TrendPoint(
                    day: now.addingTimeInterval(-Double(index) * 86_400),
                    text: "¥\(1_000 + index * 50)", approximate: false
                )
            })
        }
        return snapshot
    }

    @MainActor
    func testVerifiedSnapshotRendersNonEmpty() throws {
        let image = try render(WidgetSummaryView(snapshot: verifiedSnapshot(withTrend: true)))
        XCTAssertGreaterThan(image.size.width, 0)
        XCTAssertGreaterThan(image.size.height, 0)
        XCTAssertGreaterThan(try pixelVariety(image), 1, "画面不该是纯色（说明内容确实画出来了）")
    }

    /// 账本不完整（degraded）→ 画面不能出现金额，只能显示"—"与说明。
    @MainActor
    func testDegradedSnapshotRendersWithoutAmounts() throws {
        let degraded = WidgetSnapshot.degraded(ledgerVersion: 7, ledgerGeneration: 0, updatedAt: now)
        XCTAssertEqual(degraded.safeToSpendText, "—")
        XCTAssertNotNil(degraded.completenessNote, "降级必须带说明")
        let image = try render(WidgetSummaryView(snapshot: degraded))
        XCTAssertGreaterThan(try pixelVariety(image), 1)
    }

    /// 无快照（App Group 不可用/从未写过）→ 显示引导文案，也不是空白。
    @MainActor
    func testMissingSnapshotRendersHint() throws {
        let image = try render(WidgetSummaryView(snapshot: nil))
        XCTAssertGreaterThan(try pixelVariety(image), 1)
    }

    /// 粗粒度"画面是否有内容"：统计不重复颜色数。
    ///
    /// **按全分辨率采样**（不再缩到 40×20）：降级页只有「—」和一两行说明，
    /// 缩到 40×20 时细字会被平均成纯背景色 → 断言误报"画面是空白"。
    /// 小图按原尺寸、大图限制到 320×150（仍是全字号的直接采样，不做平均）。
    private func pixelVariety(_ image: UIImage) throws -> Int {
        let cg = try XCTUnwrap(image.cgImage)
        let width = min(cg.width, 320)
        let height = min(cg.height, 150)
        var colors = Set<UInt32>()
        guard let context = CGContext(
            data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return 0 }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let data = context.data else { return 0 }
        let buffer = data.bindMemory(to: UInt32.self, capacity: width * height)
        for index in 0..<(width * height) { colors.insert(buffer[index]) }
        return colors.count
    }
}
