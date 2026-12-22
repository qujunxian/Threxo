import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

// 千梭归档文档图标：白纸折角 + 居中的千梭品牌徽标。
// 输出完整 iconset，供 iconutil 打包成 DocumentIcon.icns。
// 用法：swift Tools/GenerateDocumentIcon.swift <out.iconset>

let canvas: CGFloat = 1024

func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

func squirclePath(size: CGFloat, n: CGFloat = 5) -> CGPath {
    let a = size / 2
    let path = CGMutablePath()
    let steps = 1024
    for i in 0...steps {
        let t = CGFloat(i) / CGFloat(steps) * 2 * .pi
        let ct = cos(t), st = sin(t)
        let x = a * copysign(pow(abs(ct), 2 / n), ct)
        let y = a * copysign(pow(abs(st), 2 / n), st)
        if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
        else { path.addLine(to: CGPoint(x: x, y: y)) }
    }
    path.closeSubpath()
    return path
}

func shuttlePath(halfLength: CGFloat, halfWidth: CGFloat, angle: CGFloat) -> CGPath {
    var top: [CGPoint] = []
    var bottom: [CGPoint] = []
    let steps = 400
    for i in 0...steps {
        let u = -1 + 2 * CGFloat(i) / CGFloat(steps)
        let w = halfWidth * pow(max(0, 1 - pow(u, 4)), 0.5)
        let along = u * halfLength
        let ca = cos(angle), sa = sin(angle)
        top.append(CGPoint(x: along * ca - w * -sa, y: along * sa - w * ca))
        bottom.append(CGPoint(x: along * ca + w * -sa, y: along * sa + w * ca))
    }
    let path = CGMutablePath()
    path.move(to: top[0])
    for p in top.dropFirst() { path.addLine(to: p) }
    for p in bottom.reversed() { path.addLine(to: p) }
    path.closeSubpath()
    return path
}

func capsulePath(from a: CGPoint, to b: CGPoint, radius: CGFloat) -> CGPath {
    let dx = b.x - a.x, dy = b.y - a.y
    let angle = atan2(dy, dx)
    let path = CGMutablePath()
    path.addArc(center: b, radius: radius, startAngle: angle - .pi / 2,
                endAngle: angle + .pi / 2, clockwise: false)
    path.addArc(center: a, radius: radius, startAngle: angle + .pi / 2,
                endAngle: angle - .pi / 2, clockwise: false)
    path.closeSubpath()
    return path
}

// MARK: - 配色

let cs = CGColorSpace(name: CGColorSpace.sRGB)!
let bgTop = rgb(0x1E3055)
let bgBottom = rgb(0x0B1322)
let bodyLight = rgb(0xFFFFFF)
let bodyShade = rgb(0xD9E3F2)

// MARK: - 千梭徽标

/// 在局部坐标系中绘制徽标，原点在中心，`size` 为底板边长。
func drawEmblem(_ ctx: CGContext, center: CGPoint, size: CGFloat) {
    let body = size
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.scaleBy(x: body / 824, y: body / 824)

    let plate = squirclePath(size: 824)
    ctx.addPath(plate)
    ctx.setFillColor(bgBottom)
    ctx.fillPath()

    ctx.saveGState()
    ctx.addPath(plate)
    ctx.clip()
    let plateGrad = CGGradient(colorsSpace: cs,
                               colors: [bgTop, bgBottom] as CFArray,
                               locations: [0, 1])!
    ctx.drawLinearGradient(plateGrad,
                           start: CGPoint(x: -412, y: 412),
                           end: CGPoint(x: 412, y: -412),
                           options: [])

    let glow = CGGradient(colorsSpace: cs,
                          colors: [rgb(0xFFFFFF, 0.16), rgb(0xFFFFFF, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.drawRadialGradient(glow,
                           startCenter: CGPoint(x: 0, y: 346), startRadius: 0,
                           endCenter: CGPoint(x: 0, y: 346), endRadius: 593,
                           options: [])

    let halo = CGGradient(colorsSpace: cs,
                          colors: [rgb(0x5AC8E8, 0.20), rgb(0x5AC8E8, 0)] as CFArray,
                          locations: [0, 1])!
    ctx.saveGState()
    ctx.setBlendMode(.screen)
    ctx.drawRadialGradient(halo,
                           startCenter: .zero, startRadius: 0,
                           endCenter: CGPoint(x: 99, y: -99), endRadius: 511,
                           options: [])
    ctx.restoreGState()

    let angle: CGFloat = -38 * .pi / 180
    let halfLength = 824 * 0.365
    let halfWidth = 824 * 0.107
    let shuttle = shuttlePath(halfLength: halfLength, halfWidth: halfWidth, angle: angle)

    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: rgb(0x000000, 0.30))
    ctx.addPath(shuttle)
    ctx.setFillColor(bodyShade)
    ctx.fillPath()
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shuttle)
    ctx.clip()
    let bodyGrad = CGGradient(colorsSpace: cs,
                              colors: [bodyLight, bodyShade] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(bodyGrad,
                           start: CGPoint(x: -247, y: 288),
                           end: CGPoint(x: 247, y: -288),
                           options: [])
    ctx.restoreGState()

    ctx.saveGState()
    ctx.addPath(shuttle)
    ctx.clip()
    let sheen = CGGradient(colorsSpace: cs,
                           colors: [rgb(0xFFFFFF, 0.0), rgb(0xFFFFFF, 0.55)] as CFArray,
                           locations: [0, 1])!
    ctx.drawLinearGradient(sheen,
                           start: CGPoint(x: 0, y: -330),
                           end: CGPoint(x: 0, y: 41),
                           options: [])
    ctx.restoreGState()

    let threadRadius = 824 * 0.018
    let normal = CGPoint(x: -sin(angle), y: cos(angle))
    let axis = CGPoint(x: cos(angle), y: sin(angle))
    for o in [-0.52, 0.0, 0.52] as [CGFloat] {
        let off = halfWidth * o
        let len = halfLength * 0.46
        let c = CGPoint(x: normal.x * off, y: normal.y * off)
        let a = CGPoint(x: c.x - axis.x * len, y: c.y - axis.y * len)
        let b = CGPoint(x: c.x + axis.x * len, y: c.y + axis.y * len)
        let thread = capsulePath(from: a, to: b, radius: threadRadius)
        ctx.saveGState()
        ctx.addPath(thread)
        ctx.clip()
        ctx.drawLinearGradient(plateGrad,
                               start: CGPoint(x: -412, y: 412),
                               end: CGPoint(x: 412, y: -412),
                               options: [])
        ctx.restoreGState()
    }

    ctx.restoreGState()
    ctx.restoreGState()
}

// MARK: - 文档图标

func drawDocument(_ ctx: CGContext) {
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(x: 0, y: 0, width: canvas, height: canvas))

    let x0: CGFloat = 142
    let x1: CGFloat = 882
    let yb: CGFloat = 92
    let yt: CGFloat = 932
    let r: CGFloat = 42
    let fold: CGFloat = 210

    let page = CGMutablePath()
    page.move(to: CGPoint(x: x0 + r, y: yb))
    page.addLine(to: CGPoint(x: x1 - r, y: yb))
    page.addArc(tangent1End: CGPoint(x: x1, y: yb),
                tangent2End: CGPoint(x: x1, y: yb + r), radius: r)
    page.addLine(to: CGPoint(x: x1, y: yt - fold))
    page.addLine(to: CGPoint(x: x1 - fold, y: yt))
    page.addLine(to: CGPoint(x: x0 + r, y: yt))
    page.addArc(tangent1End: CGPoint(x: x0, y: yt),
                tangent2End: CGPoint(x: x0, y: yt - r), radius: r)
    page.addLine(to: CGPoint(x: x0, y: yb + r))
    page.addArc(tangent1End: CGPoint(x: x0, y: yb),
                tangent2End: CGPoint(x: x0 + r, y: yb), radius: r)
    page.closeSubpath()

    ctx.saveGState()
    ctx.addPath(page)
    ctx.setFillColor(rgb(0xF6F9FE))
    ctx.fillPath()

    ctx.saveGState()
    ctx.addPath(page)
    ctx.clip()
    let pageGrad = CGGradient(colorsSpace: cs,
                              colors: [rgb(0xFFFFFF), rgb(0xE9EFF9)] as CFArray,
                              locations: [0, 1])!
    ctx.drawLinearGradient(pageGrad,
                           start: CGPoint(x: 0, y: yt),
                           end: CGPoint(x: 0, y: yb),
                           options: [])

    // 折角：从右上角翻下来的一块三角
    let flap = CGMutablePath()
    flap.move(to: CGPoint(x: x1 - fold, y: yt))
    flap.addLine(to: CGPoint(x: x1, y: yt - fold))
    flap.addLine(to: CGPoint(x: x1 - fold, y: yt - fold))
    flap.closeSubpath()
    ctx.saveGState()
    ctx.addPath(flap)
    ctx.setFillColor(rgb(0xDDE6F4))
    ctx.fillPath()
    let flapGrad = CGGradient(colorsSpace: cs,
                              colors: [rgb(0xF8FBFF), rgb(0xD3DEEF)] as CFArray,
                              locations: [0, 1])!
    ctx.saveGState()
    ctx.addPath(flap)
    ctx.clip()
    ctx.drawLinearGradient(flapGrad,
                           start: CGPoint(x: x1 - fold, y: yt),
                           end: CGPoint(x: x1, y: yt - fold),
                           options: [])
    ctx.restoreGState()

    ctx.setLineWidth(3)
    ctx.setStrokeColor(rgb(0xB9C7DC, 0.85))
    ctx.addPath(flap)
    ctx.strokePath()
    ctx.restoreGState()

    ctx.restoreGState()

    // 页面描边，保证浅色背景下轮廓清晰
    ctx.addPath(page)
    ctx.setLineWidth(5)
    ctx.setStrokeColor(rgb(0xC3CFE0, 0.9))
    ctx.strokePath()

    drawEmblem(ctx, center: CGPoint(x: canvas / 2, y: 470), size: 430)
}

// MARK: - 输出 iconset

let outputDir = URL(fileURLWithPath: CommandLine.arguments.count > 1
                    ? CommandLine.arguments[1]
                    : "DocumentIcon.iconset")
try FileManager.default.createDirectory(at: outputDir, withIntermediateDirectories: true)

let variants: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16),
    ("icon_16x16@2x", 32),
    ("icon_32x32", 32),
    ("icon_32x32@2x", 64),
    ("icon_128x128", 128),
    ("icon_128x128@2x", 256),
    ("icon_256x256", 256),
    ("icon_256x256@2x", 512),
    ("icon_512x512", 512),
    ("icon_512x512@2x", 1024),
]

for variant in variants {
    guard let ctx = CGContext(
        data: nil,
        width: variant.pixels, height: variant.pixels,
        bitsPerComponent: 8, bytesPerRow: 0,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { fatalError("no context") }
    ctx.scaleBy(x: CGFloat(variant.pixels) / canvas, y: CGFloat(variant.pixels) / canvas)
    drawDocument(ctx)
    guard let image = ctx.makeImage() else { fatalError("no image") }
    let url = outputDir.appendingPathComponent(variant.name + ".png")
    guard let dest = CGImageDestinationCreateWithURL(
        url as CFURL, UTType.png.identifier as CFString, 1, nil
    ) else { fatalError("no dest") }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { fatalError("write failed: \(url.path)") }
    print("wrote \(url.path) \(image.width)x\(image.height)")
}
