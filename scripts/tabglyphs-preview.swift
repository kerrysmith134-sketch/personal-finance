import AppKit
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

// Tab 栏手绘图标预览器（24pt 设计网格，9× 放大目检）
// 语言：填充几何 + 圆角 + 负空间（evenOdd 挖孔），与品牌 ¥ 笔画同源。

let cell: CGFloat = 216      // 24pt × 9
let gap: CGFloat = 40
let count = 4
let W = cell * CGFloat(count) + gap * CGFloat(count - 1) + gap * 2
let H = cell + gap * 2 + 130 // 下方再画一行 27pt 实尺寸 + 81pt(3x)

let cs = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: Int(W), height: Int(H), bitsPerComponent: 8,
                          bytesPerRow: 0, space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { fatalError() }
ctx.setFillColor(CGColor(red: 0.97, green: 0.97, blue: 0.98, alpha: 1))
ctx.fill(CGRect(x: 0, y: 0, width: W, height: H))

func p(_ x: CGFloat, _ y: CGFloat, scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPoint {
    // 设计网格 24×24，y 向下 → CG 向上翻转
    CGPoint(x: ox + x * scale, y: oy + (24 - y) * scale)
}

// MARK: - 1. 首页：几何房子（顶棚描边 + 圆角房体，斜切门洞）

func homePath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
    let path = CGMutablePath()
    // 屋顶 (描边三角，圆头)
    path.move(to: p(3.4, 10.9, scale: scale, ox: ox, oy: oy))
    path.addLine(to: p(12, 4.6, scale: scale, ox: ox, oy: oy))
    path.addLine(to: p(20.6, 10.9, scale: scale, ox: ox, oy: oy))
    // 房体（填充，含门洞用 evenOdd 挖）
    path.addRoundedRect(in: CGRect(x: ox + 5.4 * scale, y: oy + (24 - 19.5) * scale,
                                   width: 13.2 * scale, height: 8.4 * scale),
                        cornerWidth: 2.6 * scale, cornerHeight: 2.6 * scale)
    // 门（负空间）
    path.addRoundedRect(in: CGRect(x: ox + 10.2 * scale, y: oy + (24 - 19.5) * scale,
                                   width: 3.6 * scale, height: 4.6 * scale),
                        cornerWidth: 1.6 * scale, cornerHeight: 1.6 * scale)
    return path
}

// MARK: - 2. 账本：品牌小票（圆角票体 + 声波撕边 + ¥ 负空间）

func receiptMiniPath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
    let path = CGMutablePath()
    let left = ox + 5.2 * scale
    let right = ox + 18.8 * scale
    let topY = oy + 18.2 * scale            // 票顶（CG y-up）
    let height = 14.4 * scale               // 票体高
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

    // 票据文字线（负空间）：上长下短，读作"一条账目"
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

// MARK: - 3. 问语帐：圆角气泡 + 声波竖柱负空间

func askPath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
    let path = CGMutablePath()
    // 气泡主体（圆角矩形）
    path.addRoundedRect(in: CGRect(x: ox + 3.6 * scale, y: oy + (24 - 19.2) * scale,
                                   width: 16.8 * scale, height: 12.6 * scale),
                        cornerWidth: 4.2 * scale, cornerHeight: 4.2 * scale)
    // 尾巴（左下小三角，圆角近似）
    let tail = CGMutablePath()
    tail.move(to: p(8.4, 19.0, scale: scale, ox: ox, oy: oy))
    tail.addLine(to: p(8.0, 22.2, scale: scale, ox: ox, oy: oy))
    tail.addLine(to: p(12.6, 19.0, scale: scale, ox: ox, oy: oy))
    tail.closeSubpath()
    path.addPath(tail)
    // 三根声波竖柱（负空间，居中，中柱最高）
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

// MARK: - 4. 我的：几何人像（圆头 + 圆肩，负空间留白）

func mePath(scale: CGFloat, ox: CGFloat, oy: CGFloat) -> CGPath {
    let path = CGMutablePath()
    // 头
    let headR: CGFloat = 3.4 * scale
    path.addEllipse(in: CGRect(x: ox + 12 * scale - headR, y: oy + (24 - 10.4) * scale,
                               width: headR * 2, height: headR * 2))
    // 肩（上圆角横条，收敛的胶囊）
    path.addRoundedRect(in: CGRect(x: ox + 5.8 * scale, y: oy + (24 - 20.9) * scale,
                                   width: 12.4 * scale, height: 7.7 * scale),
                        cornerWidth: 3.8 * scale, cornerHeight: 3.8 * scale)
    return path
}

// MARK: - 绘制

func drawGlyph(_ kind: Int, scale: CGFloat, ox: CGFloat, oy: CGFloat, color: CGColor, strokeWidth: CGFloat?) {
    ctx.setFillColor(color)
    switch kind {
    case 0:
        let path = homePath(scale: scale, ox: ox, oy: oy)
        // 屋顶描边 + 房体填充
        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(1.9 * scale)
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        ctx.move(to: p(3.4, 10.9, scale: scale, ox: ox, oy: oy))
        ctx.addLine(to: p(12, 4.6, scale: scale, ox: ox, oy: oy))
        ctx.addLine(to: p(20.6, 10.9, scale: scale, ox: ox, oy: oy))
        ctx.strokePath()
        ctx.restoreGState()
        // 房体（含门洞 evenOdd）
        let body = CGMutablePath()
        body.addRoundedRect(in: CGRect(x: ox + 4.9 * scale, y: oy + (24 - 20.4) * scale,
                                       width: 14.2 * scale, height: 9.6 * scale),
                            cornerWidth: 2.8 * scale, cornerHeight: 2.8 * scale)
        body.addRoundedRect(in: CGRect(x: ox + 10.6 * scale, y: oy + (24 - 20.2) * scale,
                                       width: 2.8 * scale, height: 4.2 * scale),
                            cornerWidth: 1.3 * scale, cornerHeight: 1.3 * scale)
        ctx.addPath(body)
        ctx.fillPath(using: .evenOdd)
    case 1:
        ctx.addPath(receiptMiniPath(scale: scale, ox: ox, oy: oy))
        ctx.fillPath(using: .evenOdd)
    case 2:
        ctx.addPath(askPath(scale: scale, ox: ox, oy: oy))
        ctx.fillPath(using: .evenOdd)
    default:
        ctx.addPath(mePath(scale: scale, ox: ox, oy: oy))
        ctx.fillPath()
    }
}

let grey = CGColor(red: 0.55, green: 0.55, blue: 0.58, alpha: 1)
let teal = CGColor(red: 0.05, green: 0.42, blue: 0.45, alpha: 1)

// 第一行：9× 放大（灰色未选中 → 青色选中）
for i in 0..<count {
    let ox = gap + CGFloat(i) * (cell + gap)
    let oy = gap
    drawGlyph(i, scale: cell / 24, ox: ox, oy: oy, color: i % 2 == 0 ? grey : teal, strokeWidth: nil)
}

// 第二行：27pt 实尺寸 (3x = 81px)，左四灰右四青
let small: CGFloat = 81
for i in 0..<count {
    let ox = gap + CGFloat(i) * (small + 24)
    let oy = gap + cell + gap
    drawGlyph(i, scale: small / 24, ox: ox, oy: oy, color: grey, strokeWidth: nil)
    drawGlyph(i, scale: small / 24, ox: ox + 4 * small + 96, oy: oy, color: teal, strokeWidth: nil)
}

guard let img = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(
        URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/tabglyphs.png") as CFURL,
        UTType.png.identifier as CFString, 1, nil) else { fatalError("out") }
CGImageDestinationAddImage(dest, img, nil)
CGImageDestinationFinalize(dest)
print("glyphs preview rendered")
