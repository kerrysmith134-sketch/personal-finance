import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

// 「Quiet Intelligence」设计系统（审计 P4）：克制、干净、有质感；智能感来自信息组织，不来自装饰。
//
// 已有 tokens（RecordViews.swift）：YZSpacing / YZRadius / YZTypography / YZCard / YZBrandCard。
// 本文件补齐审计点名的缺口：**语义色**（健康/关注/风险/信息 四档，浅深色各自映射，不再各页各引一套强调色）、
// 阴影、动效时长，以及四个组件：FinancialMetric / EvidencePanel / RiskIndicator / ActionTimeline。
//
// 纪律：
//   · 语义色的 foreground 角色在卡片底色上对比度 ≥ 4.5:1（DesignSystemTokenTests 锁死）；
//   · 间距落在 4pt 网格；动效 160–220ms；最小点击区 44pt；
//   · 不用 emoji 做状态；状态图标由 severity 决定，一处定义。

// MARK: - 语义色

public enum YZSemanticLevel: String, CaseIterable, Sendable {
    /// 健康 / 已验证 / 已办。
    case healthy
    /// 需要关注 / 待确认。
    case attention
    /// 风险 / 未完成 / 失败。
    case risk
    /// 信息 / 预测（不是判断，是说明）。
    case info
    /// 中性。
    case neutral

    public var icon: YZIconName {
        switch self {
        case .healthy: return .healthy
        case .attention: return .attention
        case .risk: return .risk
        case .info: return .info
        case .neutral: return .neutral
        }
    }

    /// Compatibility bridge for existing Label(systemImage:) call sites.
    @MainActor public var systemImage: String { icon.resolvedSymbol }
}

public enum YZSemanticColor {
    /// 品牌深青（审计建议主色），与 Assets 里的 AccentColor 同源。
    public static let brand = Color(red: 0x0D / 255, green: 0x6B / 255, blue: 0x73 / 255)
    /// 交互青。
    public static let interactive = Color(red: 0x26 / 255, green: 0x8F / 255, blue: 0x99 / 255)
    /// 深墨色（浅色模式的正文/标题）。
    public static let ink = Color(red: 0x17 / 255, green: 0x23 / 255, blue: 0x1F / 255)
    /// 浅背景。
    public static let canvas = Color(red: 0xF4 / 255, green: 0xF7 / 255, blue: 0xF5 / 255)
    /// 辅助灰。
    public static let muted = Color(red: 0x68 / 255, green: 0x77 / 255, blue: 0x6F / 255)

    /// 文字 / 图标用（高对比）。
    public static func foreground(_ level: YZSemanticLevel) -> Color {
        switch level {
        case .healthy: return dynamic(light: 0x0B5F66, dark: 0x5FD0D8)
        case .attention: return dynamic(light: 0x8A5A00, dark: 0xF2C14E)
        case .risk: return dynamic(light: 0xB3261E, dark: 0xFF8A80)
        case .info: return dynamic(light: 0x2F5D8A, dark: 0x8FC5F5)
        case .neutral: return dynamic(light: 0x4B5A52, dark: 0xB8C4BD)
        }
    }

    /// 底色 / 描边用（低饱和，不大面积彩色块）。
    public static func tint(_ level: YZSemanticLevel) -> Color {
        foreground(level).opacity(0.12)
    }

    static func dynamic(light: UInt32, dark: UInt32) -> Color {
        #if os(iOS)
        return Color(UIColor { trait in
            let value = trait.userInterfaceStyle == .dark ? dark : light
            return UIColor(
                red: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        })
        #else
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let value = isDark ? dark : light
            return NSColor(
                srgbRed: CGFloat((value >> 16) & 0xFF) / 255,
                green: CGFloat((value >> 8) & 0xFF) / 255,
                blue: CGFloat(value & 0xFF) / 255,
                alpha: 1
            )
        })
        #endif
    }

    /// 供测试/无障碍读取的 RGB（0…1）。
    public static func rgb(_ color: Color, dark: Bool) -> (r: Double, g: Double, b: Double) {
        #if os(iOS)
        let traits = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let resolved = UIColor(color).resolvedColor(with: traits)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        resolved.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (Double(r), Double(g), Double(b))
        #else
        let appearance = NSAppearance(named: dark ? .darkAqua : .aqua)!
        var resolved = NSColor.clear
        appearance.performAsCurrentDrawingAppearance {
            resolved = NSColor(color).usingColorSpace(.sRGB) ?? .clear
        }
        return (Double(resolved.redComponent), Double(resolved.greenComponent), Double(resolved.blueComponent))
        #endif
    }

    /// WCAG 对比度。
    public static func contrast(_ a: (r: Double, g: Double, b: Double), _ b: (r: Double, g: Double, b: Double)) -> Double {
        func luminance(_ c: (r: Double, g: Double, b: Double)) -> Double {
            func channel(_ v: Double) -> Double { v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
            return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b)
        }
        let l1 = luminance(a), l2 = luminance(b)
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}

// MARK: - 阴影 / 动效

public enum YZShadow {
    /// 卡片静置：几乎看不见，只用来分层。
    public static let card = (color: Color.black.opacity(0.06), radius: CGFloat(8), y: CGFloat(2))
    /// 浮层 / 提示条。
    public static let floating = (color: Color.black.opacity(0.18), radius: CGFloat(12), y: CGFloat(4))
}

public enum YZMotion {
    /// 主区间 160–220ms（审计规范）。
    public static let standard = Animation.snappy(duration: 0.20)
    public static let quick = Animation.snappy(duration: 0.16)
    public static let standardSeconds: Double = 0.20
    public static let quickSeconds: Double = 0.16

    /// Reduce Motion：开启时返回 `nil`（`.animation(nil, value:)` 即禁用；`withAnimation(nil)` 直接改状态）。
    /// 所有自定义动效统一走这里——状态变化仍然发生，只是不做位移/缩放/滚动动画。
    public static func respectingReduceMotion(_ reduce: Bool, _ animation: Animation = YZMotion.standard) -> Animation? {
        reduce ? nil : animation
    }
}

public extension YZSpacing {
    /// 24：区块之间。
    static let xLarge: CGFloat = 24
    /// 32：页面级留白。
    static let xxLarge: CGFloat = 32
    /// 页面边距 20（审计规范）。
    static let pageMargin: CGFloat = 20
    /// 最小点击区 44（Apple HIG 硬指标）。
    static let minTapTarget: CGFloat = 44
}

// MARK: - 区块标题（统一的"第几层"标题样式）

public struct YZSectionHeader: View {
    let title: String
    let systemImage: String
    var subtitle: String?
    var tint: Color = YZSemanticColor.brand

    public init(_ title: String, systemImage: String, subtitle: String? = nil, tint: Color = YZSemanticColor.brand) {
        self.title = title
        self.systemImage = systemImage
        self.subtitle = subtitle
        self.tint = tint
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label(title, systemImage: systemImage)
                .font(YZTypography.sectionHeader)
                .foregroundStyle(tint)
            if let subtitle {
                Text(subtitle)
                    .font(YZTypography.micro)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - FinancialMetric（核心金额 + 说明，数字排版统一）

public struct YZFinancialMetric: View {
    let title: String
    let amount: String
    var caption: String?
    var level: YZSemanticLevel = .neutral
    var approximate = false

    public init(title: String, amount: String, caption: String? = nil, level: YZSemanticLevel = .neutral, approximate: Bool = false) {
        self.title = title
        self.amount = amount
        self.caption = caption
        self.level = level
        self.approximate = approximate
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(YZTypography.meta)
                .foregroundStyle(.secondary)
            Text(amount)
                .font(YZTypography.amount)
                .monospacedDigit()
                .foregroundStyle(YZSemanticColor.foreground(level))
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .accessibilityLabel("\(title) \(amount)\(approximate ? "，约数" : "")")
            if let caption {
                Text(caption)
                    .font(YZTypography.micro)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - EvidencePanel（"这个数怎么来的"：默认折叠，一行一条证据）

public struct YZEvidencePanel: View {
    let rows: [String]
    var title = "这个数怎么来的"
    @State private var expanded = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(rows: [String], title: String = "这个数怎么来的") {
        self.rows = rows
        self.title = title
    }

    public var body: some View {
        if !rows.isEmpty {
            VStack(alignment: .leading, spacing: YZSpacing.small) {
                Button {
                    withAnimation(YZMotion.respectingReduceMotion(reduceMotion, YZMotion.standard)) { expanded.toggle() }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(YZTypography.icon(11))
                        Text(title)
                            .font(YZTypography.meta)
                        Text("\(rows.count) 条")
                            .font(YZTypography.micro)
                            .foregroundStyle(.tertiary)
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .frame(minHeight: YZSpacing.minTapTarget)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(title)，\(rows.count) 条")
                .accessibilityValue(expanded ? "已展开" : "已折叠")
                if expanded {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Circle()
                                    .fill(YZSemanticColor.interactive.opacity(0.6))
                                    .frame(width: 5, height: 5)
                                    .padding(.top, 6)
                                Text(row)
                                    .font(YZTypography.meta)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.leading, 4)
                    .transition(.opacity)
                }
            }
        }
    }
}

// MARK: - RiskIndicator（一条风险：等级色 + 标题 + 数字证据）

public struct YZRiskIndicator: View {
    let level: YZSemanticLevel
    let title: String
    let detail: String

    public init(level: YZSemanticLevel, title: String, detail: String) {
        self.level = level
        self.title = title
        self.detail = detail
    }

    public var body: some View {
        HStack(alignment: .top, spacing: YZSpacing.medium) {
            YZIcon(level.icon, size: 15, tint: YZSemanticColor.foreground(level), decorative: true)
                .frame(width: 28, height: 28)
                .background(YZSemanticColor.tint(level), in: Circle())
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(YZTypography.primary.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(level == .risk ? "高风险" : level == .attention ? "需要关注" : "提示")：\(title)。\(detail)")
    }
}

// MARK: - AgentStatusHeader（docs/47 §9：代理状态的可视形态）

/// 代理状态 pill：图标 + 文字 + 语义色（颜色不是唯一信息通道）。
/// 四态来自 `HomeAgentStatus`（已更新 / 有待办 / 数据不全 / 暂不可用）——不造假「正在思考」。
public struct YZAgentStatusBadge: View {
    public let status: HomeAgentStatus

    public init(status: HomeAgentStatus) { self.status = status }

    public var body: some View {
        HStack(spacing: 3) {
            YZIcon(status.icon, size: 11, tint: YZSemanticColor.foreground(status.level), decorative: true)
            Text(status.title)
                .font(YZTypography.micro.weight(.semibold))
                .foregroundStyle(YZSemanticColor.foreground(status.level))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(YZSemanticColor.tint(status.level), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("语账状态：\(status.title)。\(status.detail)")
    }
}

/// 空态（docs/47 §9 EmptyState）：有意义的下一步——不只是"暂无数据"。
public struct YZEmptyState: View {
    public let icon: YZIconName
    public let title: String
    public let detail: String

    public init(icon: YZIconName, title: String, detail: String) {
        self.icon = icon
        self.title = title
        self.detail = detail
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 10) {
            YZIcon(icon, size: 16, tint: YZSemanticColor.muted, decorative: true)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(YZTypography.primary.weight(.medium))
                    .foregroundStyle(.primary)
                Text(detail)
                    .font(YZTypography.meta)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(YZSpacing.large)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: YZRadius.card, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)。\(detail)")
    }
}

// MARK: - ActionTimeline（代理做了什么：每一步带状态）

public struct YZActionTimeline: View {
    public enum StepState: Sendable {
        case done, active, pending, failed
    }

    public struct Step: Identifiable, Sendable {
        public let id: String
        public let title: String
        public var subtitle: String?
        public var state: StepState
        public init(id: String, title: String, subtitle: String? = nil, state: StepState) {
            self.id = id
            self.title = title
            self.subtitle = subtitle
            self.state = state
        }

        var level: YZSemanticLevel {
            switch state {
            case .done: return .healthy
            case .active: return .info
            case .pending: return .neutral
            case .failed: return .risk
            }
        }

        var icon: YZIconName {
            switch state {
            case .done: return .approve
            case .active: return .execute
            case .pending: return .unknown
            case .failed: return .failed
            }
        }

        @MainActor var systemImage: String { icon.resolvedSymbol }
    }

    let steps: [Step]

    public init(steps: [Step]) { self.steps = steps }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                HStack(alignment: .top, spacing: YZSpacing.medium) {
                    VStack(spacing: 0) {
                        YZIcon(step.icon, size: 11, tint: YZSemanticColor.foreground(step.level), decorative: true)
                            .frame(width: 22, height: 22)
                            .background(YZSemanticColor.tint(step.level), in: Circle())
                        if index < steps.count - 1 {
                            Rectangle()
                                .fill(Color.secondary.opacity(0.25))
                                .frame(width: 1.5)
                                .frame(minHeight: 18)
                        }
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(step.title)
                            .font(YZTypography.primary)
                            .foregroundStyle(step.state == .pending ? Color.secondary : Color.primary)
                        if let subtitle = step.subtitle {
                            Text(subtitle)
                                .font(YZTypography.micro)
                                .foregroundStyle(.tertiary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .padding(.bottom, index < steps.count - 1 ? 10 : 0)
            }
        }
    }
}
