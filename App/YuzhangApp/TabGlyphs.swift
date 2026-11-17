import SwiftUI
import CoreGraphics
import UIKit

// 语账手绘 Tab 图标（设计语言：填充 + 圆角 + 负空间，与品牌 ¥ 笔画同源）
// 几何在 scripts/tabglyphs-preview.swift 中先行目检验证后原样移植（CG y-up，24×24 设计网格）。
// 输出为 template UIImage（透明背景 + 黑字身），由系统按 tint（品牌青）着色。

enum TabGlyphKind: Int, CaseIterable {
    case home, ledger, ask, finance, me

    var accessibilityLabel: String {
        switch self {
        case .home: return "首页"
        case .ledger: return "账本"
        case .ask: return "问语账"
        case .finance: return "财务"
        case .me: return "我的"
        }
    }

    /// SF 兜底（ImageRenderer 异常时不让 Tab 空显）
    var fallbackSymbol: String {
        switch self {
        case .home: return "house.fill"
        case .ledger: return "receipt.fill"
        case .ask: return "questionmark.bubble.fill"
        case .finance: return "chart.pie.fill"
        case .me: return "person.crop.circle.fill"
        }
    }
}

enum TabGlyphs {
    private static let designSize: CGFloat = 24
    /// 目标视觉尺寸 27pt 画布（对齐系统 Tab 图标观感）；像素密度由 format.scale 处理
    private static let pointSide: CGFloat = 27
    /// 24 设计网格 → 27pt 画布的缩放
    private static let renderScale: CGFloat = 27.0 / 24.0

    /// MainActor 上构建一次的 template 图像。
    @MainActor private static let images: [TabGlyphKind: UIImage] = {
        var result: [TabGlyphKind: UIImage] = [:]
        for kind in TabGlyphKind.allCases {
            if let image = render(kind) {
                result[kind] = image
            }
        }
        return result
    }()

    @MainActor
    static func image(for kind: TabGlyphKind) -> UIImage? {
        images[kind]?.withRenderingMode(.alwaysTemplate)
    }

    // MARK: - 渲染

    @MainActor
    private static func render(_ kind: TabGlyphKind) -> UIImage? {
        let side = pointSide
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: side, height: side), format: {
            let format = UIGraphicsImageRendererFormat()
            format.opaque = false
            format.scale = 3
            return format
        }())
        return renderer.image { context in
            let ctx = context.cgContext
            // UIKit 的绘图上下文是 y-down，而几何按 CG y-up 设计（已目检验证）——翻转对齐
            ctx.translateBy(x: 0, y: side)
            ctx.scaleBy(x: 1, y: -1)
            ctx.setFillColor(UIColor.black.cgColor)
            let path: CGPath
            switch kind {
            case .home: path = homePath(scale: renderScale, ox: 0, oy: 0)
            case .ledger: path = receiptPath(scale: renderScale, ox: 0, oy: 0)
            case .ask: path = askPath(scale: renderScale, ox: 0, oy: 0)
            case .finance: path = financePath(scale: renderScale, ox: 0, oy: 0)
            case .me: path = mePath(scale: renderScale, ox: 0, oy: 0)
            }
            if kind == .home {
                // 屋顶描边 + 房体填充
                ctx.saveGState()
                ctx.setStrokeColor(UIColor.black.cgColor)
                ctx.setLineWidth(1.9 * renderScale)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.move(to: p(3.4, 10.9, scale: renderScale, ox: 0, oy: 0))
                ctx.addLine(to: p(12, 4.6, scale: renderScale, ox: 0, oy: 0))
                ctx.addLine(to: p(20.6, 10.9, scale: renderScale, ox: 0, oy: 0))
                ctx.strokePath()
                ctx.restoreGState()
            }
            ctx.addPath(path)
            ctx.fillPath(using: .evenOdd)
        }
    }

    // MARK: - 几何（CG y-up，坐标与预览器一致）

    private static func p(_ x: CGFloat, _ y: CGFloat, scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPoint {
        CGPoint(x: ox + x * scale, y: oy + (24 - y) * scale)
    }

    /// 首页：几何房子（屋顶描边 + 房体含门洞）
    private static func homePath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
        let body = CGMutablePath()
        body.addRoundedRect(in: CGRect(x: ox + 4.9 * scale, y: oy + (24 - 20.4) * scale,
                                       width: 14.2 * scale, height: 9.6 * scale),
                            cornerWidth: 2.8 * scale, cornerHeight: 2.8 * scale)
        body.addRoundedRect(in: CGRect(x: ox + 10.6 * scale, y: oy + (24 - 20.4) * scale,
                                       width: 2.8 * scale, height: 4.2 * scale),
                            cornerWidth: 1.3 * scale, cornerHeight: 1.3 * scale)
        return body
    }

    /// 账本：品牌小票（圆角票体 + 声波撕边 + 两行票据文字负空间）
    private static func receiptPath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let left = ox + 5.2 * scale
        let right = ox + 18.8 * scale
        let topY = oy + 18.2 * scale
        let height = 14.4 * scale
        let corner: CGFloat = 2.6 * scale
        let bottomY = topY - height
        let scallops = 3
        let r = (right - left) / 2 / CGFloat(scallops)
        let waveCenterY = bottomY + r

        path.move(to: CGPoint(x: left, y: topY - corner))
        path.addArc(center: CGPoint(x: left + corner, y: topY - corner), radius: corner,
                    startAngle: .pi, endAngle: .pi / 2, clockwise: true)
        path.addLine(to: CGPoint(x: right - corner, y: topY))
        path.addArc(center: CGPoint(x: right - corner, y: topY - corner), radius: corner,
                    startAngle: .pi / 2, endAngle: 0, clockwise: true)
        path.addLine(to: CGPoint(x: right, y: waveCenterY))
        var x = right
        for _ in 0..<scallops {
            path.addArc(center: CGPoint(x: x - r, y: waveCenterY), radius: r,
                        startAngle: 0, endAngle: .pi, clockwise: true)
            x -= 2 * r
        }
        path.closeSubpath()

        let lineX = left + (right - left) * 0.18
        let lineW1 = (right - left) * 0.64
        let lineW2 = (right - left) * 0.42
        let lineH: CGFloat = 1.35 * scale
        let lineY1 = topY - height * 0.42
        let lineY2 = topY - height * 0.42 - lineH - 1.5 * scale
        path.addRoundedRect(in: CGRect(x: lineX, y: lineY1, width: lineW1, height: lineH),
                            cornerWidth: lineH / 2, cornerHeight: lineH / 2)
        path.addRoundedRect(in: CGRect(x: lineX, y: lineY2, width: lineW2, height: lineH),
                            cornerWidth: lineH / 2, cornerHeight: lineH / 2)
        return path
    }

    /// 问语账：圆角气泡 + 尾巴 + 三根声波竖柱负空间
    private static func askPath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: ox + 3.6 * scale, y: oy + (24 - 19.2) * scale,
                                       width: 16.8 * scale, height: 12.6 * scale),
                            cornerWidth: 4.2 * scale, cornerHeight: 4.2 * scale)
        let tail = CGMutablePath()
        tail.move(to: p(8.4, 19.0, scale: scale, ox: ox, oy: oy))
        tail.addLine(to: p(8.0, 22.2, scale: scale, ox: ox, oy: oy))
        tail.addLine(to: p(12.6, 19.0, scale: scale, ox: ox, oy: oy))
        tail.closeSubpath()
        path.addPath(tail)

        let heights: [CGFloat] = [4.6, 7.2, 4.6]
        let barW: CGFloat = 1.6 * scale
        let gapW: CGFloat = 1.5 * scale
        let total = 3 * barW + 2 * gapW
        var x = ox + 12 * scale - total / 2
        let centerY = oy + (24 - 12.9) * scale
        for h in heights {
            let hh = h * scale
            path.addRoundedRect(in: CGRect(x: x, y: centerY - hh / 2, width: barW, height: hh),
                                cornerWidth: barW / 2, cornerHeight: barW / 2)
            x += barW + gapW
        }
        return path
    }

    /// 财务：环形饼图（外环 − 内圆 − 切掉一角 = 可读的"资产构成"意象）。
    private static func financePath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let center = p(12, 12, scale: scale, ox: ox, oy: oy)
        let outerRadius = 8.2 * scale
        let innerRadius = 3.4 * scale
        path.addEllipse(in: CGRect(x: center.x - outerRadius, y: center.y - outerRadius,
                                   width: outerRadius * 2, height: outerRadius * 2))
        path.addEllipse(in: CGRect(x: center.x - innerRadius, y: center.y - innerRadius,
                                   width: innerRadius * 2, height: innerRadius * 2))
        // 切掉右上角 1/8：让"饼图"有方向感（不是甜甜圈）
        let wedge = CGMutablePath()
        wedge.move(to: center)
        wedge.addLine(to: CGPoint(x: center.x, y: center.y + outerRadius * 1.2))
        wedge.addArc(center: center, radius: outerRadius * 1.2,
                     startAngle: 0.658, endAngle: .pi / 2, clockwise: false)
        wedge.closeSubpath()
        path.addPath(wedge)
        return path
    }

    /// 我的：几何人像（圆头 + 圆肩）
    private static func mePath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
        let path = CGMutablePath()
        let headR: CGFloat = 3.4 * scale
        path.addEllipse(in: CGRect(x: ox + 12 * scale - headR, y: oy + (24 - 10.4) * scale,
                                   width: headR * 2, height: headR * 2))
        path.addRoundedRect(in: CGRect(x: ox + 5.8 * scale, y: oy + (24 - 20.9) * scale,
                                       width: 12.4 * scale, height: 7.7 * scale),
                            cornerWidth: 3.8 * scale, cornerHeight: 3.8 * scale)
        return path
    }
}

/// Tab item 图标（手绘优先，SF 兜底）。
struct BrandTabIcon: View {
    let kind: TabGlyphKind
    @MainActor private static var cache: [TabGlyphKind: UIImage] = [:]

    var body: some View {
        Group {
            if let image = TabGlyphs.image(for: kind) {
                Image(uiImage: image).renderingMode(.template)
            } else {
                Image(systemName: kind.fallbackSymbol)
            }
        }
    }
}
