import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// 语账 App 图标渲染器 v2
// 概念：小票（记账）+ 声波撕边（语音）——"说一句话，账就记好了"的视觉双关。
// 规格：1024 无 alpha；明/暗/着色三变体；内容预留系统圆角遮罩安全区。
// 用法: swift scripts/genicon.swift <输出目录>

let size = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()

func makeContext() -> CGContext {
    guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                              bytesPerRow: 0, space: colorSpace,
                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
        fatalError("ctx")
    }
    return ctx
}

func cgColor(_ hex: UInt32, alpha: CGFloat = 1) -> CGColor {
    CGColor(red: CGFloat((hex >> 16) & 0xFF) / 255,
            green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255,
            alpha: alpha)
}

// MARK: - 背景（灯光从上方来的层次）

func drawBackground(_ ctx: CGContext, variant: String) {
    let top: CGColor, bottom: CGColor
    switch variant {
    case "dark":
        top = cgColor(0x0E3A44); bottom = cgColor(0x03141C)
    case "tinted":
        top = cgColor(0x5A5A5E); bottom = cgColor(0x2C2C2E)
    default:
        top = cgColor(0x1E8E8E); bottom = cgColor(0x083A47)
    }
    let gradient = CGGradient(colorsSpace: colorSpace, colors: [top, bottom] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 1024), end: CGPoint(x: 512, y: 0), options: [])

    // 顶部柔光（主光源）
    let glow = CGGradient(colorsSpace: colorSpace,
                          colors: [cgColor(0xFFFFFF, alpha: variant == "tinted" ? 0.10 : 0.18),
                                   cgColor(0xFFFFFF, alpha: 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: 512, y: 840), startRadius: 0,
                           endCenter: CGPoint(x: 512, y: 840), endRadius: 620, options: [])

    // 底部收暗（纵深）
    let vignette = CGGradient(colorsSpace: colorSpace,
                              colors: [cgColor(0x000000, alpha: 0), cgColor(0x000000, alpha: 0.22)] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(vignette, start: CGPoint(x: 512, y: 300), end: CGPoint(x: 512, y: 0), options: [])

}


// MARK: - 小票 + 声波撕边（品牌主符号）

/// 小票路径：上部圆角矩形，下缘为连续的向下半圆声波——像被"说"出来的小票。
func receiptPath(centerX: CGFloat, top: CGFloat, width: CGFloat, bodyHeight: CGFloat, scallops: Int) -> CGPath {
    let path = CGMutablePath()
    let left = centerX - width / 2
    let right = centerX + width / 2
    let corner: CGFloat = 64
    let bottomY = top - bodyHeight
    let r = (width / 2) / CGFloat(scallops)
    let waveY = bottomY + r

    path.move(to: CGPoint(x: left, y: top - corner))
    path.addArc(center: CGPoint(x: left + corner, y: top - corner), radius: corner,
                startAngle: .pi, endAngle: .pi / 2, clockwise: true)
    path.addLine(to: CGPoint(x: right - corner, y: top))
    path.addArc(center: CGPoint(x: right - corner, y: top - corner), radius: corner,
                startAngle: .pi / 2, endAngle: 0, clockwise: true)
    path.addLine(to: CGPoint(x: right, y: waveY))
    // 下缘声波：连续向下半圆（撕边 × 声波）
    var x = right
    for _ in 0..<scallops {
        path.addArc(center: CGPoint(x: x - r, y: waveY), radius: r,
                    startAngle: 0, endAngle: .pi, clockwise: true)
        x -= 2 * r
    }
    path.closeSubpath()
    return path
}

func drawMark(_ ctx: CGContext, variant: String, scale: CGFloat = 1, glow: Bool) {
    let centerX: CGFloat = 512
    let top: CGFloat = 862
    let width: CGFloat = 468 * scale
    let body: CGFloat = 586 * scale
    let path = receiptPath(centerX: centerX, top: top, width: width, bodyHeight: body, scallops: 5)

    // 投影（脱离背景、贴进光里）
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -24), blur: 46,
                  color: cgColor(0x000000, alpha: variant == "dark" ? 0.60 : 0.28))
    ctx.addPath(path)
    ctx.setFillColor(cgColor(0xFFFFFF))
    ctx.fillPath()
    ctx.restoreGState()

    if glow && variant == "dark" {
        ctx.saveGState()
        ctx.setShadow(offset: .zero, blur: 64, color: cgColor(0x3FD8C8, alpha: 0.40))
        ctx.addPath(path)
        ctx.setFillColor(cgColor(0xFFFFFF, alpha: 0.01))
        ctx.fillPath()
        ctx.restoreGState()
    }

    // 票面唯一主角：几何粗 ¥（与撕边的声波叙事互补：声音 → 一笔账）
    let ink = variant == "tinted" ? cgColor(0x1C1C1E) : cgColor(0x0A3B46)
    let stroke: CGFloat = 62 * scale
    ctx.setStrokeColor(ink)
    ctx.setLineWidth(stroke)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)

    let cx: CGFloat = centerX
    let cy: CGFloat = top - 286 * scale   // ¥ 光心（票面可视区中心）
    let armW: CGFloat = 102 * scale
    let armH: CGFloat = 108 * scale
    let meet = CGPoint(x: cx, y: cy + 14 * scale)
    let stemBottom = CGPoint(x: cx, y: cy - 162 * scale)

    // Y 形：两臂 + 竖杆（一笔连成，圆角转折）
    ctx.move(to: CGPoint(x: cx - armW, y: cy + armH))
    ctx.addLine(to: meet)
    ctx.addLine(to: stemBottom)
    ctx.move(to: CGPoint(x: cx + armW, y: cy + armH))
    ctx.addLine(to: meet)
    ctx.strokePath()

    // 两道横杠（¥ 的记账感）
    ctx.setLineWidth(stroke * 0.9)
    ctx.move(to: CGPoint(x: cx - 88 * scale, y: cy - 36 * scale))
    ctx.addLine(to: CGPoint(x: cx + 88 * scale, y: cy - 36 * scale))
    ctx.move(to: CGPoint(x: cx - 88 * scale, y: cy - 104 * scale))
    ctx.addLine(to: CGPoint(x: cx + 88 * scale, y: cy - 104 * scale))
    ctx.strokePath()
}

func render(variant: String, glow: Bool, to url: URL) {
    let ctx = makeContext()
    drawBackground(ctx, variant: variant)
    drawMark(ctx, variant: variant, glow: glow)
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fatalError("dest")
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("finalize") }
    print("rendered \(variant) -> \(url.lastPathComponent)")
}

let outDir = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : ".")
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)
// 文件名必须与 `Assets.xcassets/AppIcon.appiconset/Contents.json` 里的 `filename` 完全一致：
// 此前输出的是 `icon-light-1024.png`，而资源目录引用 `icon-light.png`——
// 于是"重新生成图标"会静默产出三个没人用的文件，图标看起来没变（最难查的一类）。
render(variant: "light", glow: false, to: outDir.appendingPathComponent("icon-light.png"))
render(variant: "dark", glow: true, to: outDir.appendingPathComponent("icon-dark.png"))
render(variant: "tinted", glow: false, to: outDir.appendingPathComponent("icon-tinted.png"))
