import XCTest
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif
@testable import YuzhangProduct

/// 审计 P4「Quiet Intelligence」设计系统：令牌审计。
///
/// 这些不是"美观测试"，是把规范写成可执行的约束：间距落在 4pt 网格、圆角在规范区间、
/// 语义色在浅/深色卡片底上对比度 ≥ 4.5:1（否则"风险"两个字在灰底上看不清，语义就失效了）。
@MainActor
final class DesignSystemTokenTests: XCTestCase {
    // 第 191 轮：间距 4pt 网格；页面边距 20；最小点击区 44。
    func testSpacingFollowsFourPointGrid() {
        for value in [YZSpacing.small, YZSpacing.medium, YZSpacing.large, YZSpacing.xLarge, YZSpacing.xxLarge, YZSpacing.pageMargin] {
            XCTAssertEqual(value.truncatingRemainder(dividingBy: 4), 0, "\(value) 不在 4pt 网格上")
        }
        XCTAssertEqual(YZSpacing.pageMargin, 20)
        XCTAssertEqual(YZSpacing.minTapTarget, 44)
        XCTAssertEqual(YZSpacing.barControlSide, YZSpacing.minTapTarget, "输入条控件就是最小点击区")
        XCTAssertEqual(YZSpacing.xxLarge, 32)
    }

    // 第 192 轮：卡片圆角 16–20；小控件 10–12。
    func testRadiusRanges() {
        XCTAssertTrue((16...20).contains(YZRadius.card), "卡片圆角 \(YZRadius.card)")
        XCTAssertTrue((10...12).contains(YZRadius.tile), "图标底板圆角 \(YZRadius.tile)")
        XCTAssertTrue((10...12).contains(YZRadius.cell), "小控件圆角 \(YZRadius.cell)")
    }

    // 第 193 轮：动效主区间 160–220ms。
    func testMotionDurations() {
        for seconds in [YZMotion.standardSeconds, YZMotion.quickSeconds] {
            XCTAssertTrue((0.16...0.22).contains(seconds), "\(seconds)s 超出 160–220ms")
        }
    }

    // 第 194 轮（核心）：语义色前景在浅色/深色卡片底上对比度 ≥ 4.5:1。
    func testSemanticForegroundsMeetContrastOnCards() {
        func background(dark: Bool) -> (r: Double, g: Double, b: Double) {
            #if os(iOS)
            let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            UIColor.secondarySystemBackground.resolvedColor(with: traits).getRed(&r, green: &g, blue: &b, alpha: &a)
            return (Double(r), Double(g), Double(b))
            #else
            let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
            var resolved = NSColor.clear
            appearance.performAsCurrentDrawingAppearance {
                resolved = NSColor.controlBackgroundColor.usingColorSpace(.sRGB) ?? .clear
            }
            return (Double(resolved.redComponent), Double(resolved.greenComponent), Double(resolved.blueComponent))
            #endif
        }
        for level in YZSemanticLevel.allCases {
            for dark in [false, true] {
                let ratio = YZSemanticColor.contrast(
                    YZSemanticColor.rgb(YZSemanticColor.foreground(level), dark: dark), background(dark: dark)
                )
                XCTAssertGreaterThanOrEqual(ratio, 4.5, "\(level.rawValue) \(dark ? "深色" : "浅色") 对比度 \(String(format: "%.2f", ratio))")
            }
        }
        // 品牌主色在浅色卡片上也要能当文字用（区块标题用它）。
        XCTAssertGreaterThanOrEqual(
            YZSemanticColor.contrast(YZSemanticColor.rgb(YZSemanticColor.brand, dark: false), background(dark: false)), 4.5
        )
    }

    // 第 195 轮：语义色浅深色映射确实不同（不是一套颜色硬套两种模式）。
    func testSemanticColorsAdaptToDarkMode() {
        for level in YZSemanticLevel.allCases {
            let light = YZSemanticColor.rgb(YZSemanticColor.foreground(level), dark: false)
            let dark = YZSemanticColor.rgb(YZSemanticColor.foreground(level), dark: true)
            XCTAssertTrue(light != dark, "\(level.rawValue) 浅深色相同")
        }
    }

    // 第 196 轮：动作时间线的状态 → 语义等级映射（失败是风险、进行中是信息）。
    func testActionTimelineMapsStatesToLevels() {
        XCTAssertEqual(YZActionTimeline.Step(id: "a", title: "t", state: .done).level, .healthy)
        XCTAssertEqual(YZActionTimeline.Step(id: "a", title: "t", state: .active).level, .info)
        XCTAssertEqual(YZActionTimeline.Step(id: "a", title: "t", state: .pending).level, .neutral)
        XCTAssertEqual(YZActionTimeline.Step(id: "a", title: "t", state: .failed).level, .risk)
        for level in YZSemanticLevel.allCases {
            XCTAssertFalse(level.systemImage.contains("😀"), "状态图标不用 emoji")
            #if os(iOS)
            XCTAssertFalse(UIImage(systemName: level.systemImage) == nil, "\(level.systemImage) 不是有效的 SF Symbol")
            #else
            XCTAssertFalse(NSImage(systemSymbolName: level.systemImage, accessibilityDescription: nil) == nil, "\(level.systemImage) 不是有效的 SF Symbol")
            #endif
        }
    }
}
