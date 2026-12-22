import Cocoa
import CoreGraphics

// 生成 MiVolume 图标：深色渐变底 + 显示器轮廓 + 音量波纹
// 用法: swift makeicon.swift <输出目录>

let S: CGFloat = 1024
let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."

func makeImage() -> NSImage {
    let img = NSImage(size: NSSize(width: S, height: S))
    img.lockFocus()
    guard let ctx = NSGraphicsContext.current?.cgContext else { img.unlockFocus(); return img }

    // ---- 背景：圆角方形 + 深色渐变 ----
    let bgRect = NSRect(x: 0, y: 0, width: S, height: S)
    let bgPath = NSBezierPath(roundedRect: bgRect, xRadius: 230, yRadius: 230)
    bgPath.addClip()
    let gradient = NSGradient(colors: [
        NSColor(srgbRed: 0.16, green: 0.18, blue: 0.24, alpha: 1.0),
        NSColor(srgbRed: 0.06, green: 0.07, blue: 0.10, alpha: 1.0)
    ])!
    gradient.draw(in: bgRect, angle: -90)

    // 顶部高光
    ctx.saveGState()
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                          colors: [NSColor(white: 1, alpha: 0.10).cgColor,
                                   NSColor(white: 1, alpha: 0.0).cgColor] as CFArray,
                          locations: [0, 1])!
    ctx.drawLinearGradient(glow, start: CGPoint(x: S/2, y: S), end: CGPoint(x: S/2, y: S*0.55), options: [])
    ctx.restoreGState()

    // ---- 显示器外框 ----
    let screenRect = NSRect(x: 176, y: 356, width: 672, height: 396)
    let screenPath = NSBezierPath(roundedRect: screenRect, xRadius: 44, yRadius: 44)
    NSColor(white: 1.0, alpha: 0.92).setStroke()
    screenPath.lineWidth = 26
    screenPath.stroke()

    // 底座支柱 + 底板
    let stem = NSBezierPath(roundedRect: NSRect(x: 486, y: 300, width: 52, height: 58), xRadius: 14, yRadius: 14)
    NSColor(white: 1.0, alpha: 0.92).setFill()
    stem.fill()
    let base = NSBezierPath(roundedRect: NSRect(x: 386, y: 258, width: 252, height: 34), xRadius: 17, yRadius: 17)
    base.fill()

    // ---- 屏幕里的音量符号（扬声器 + 三档波纹）----
    let accent = NSColor(srgbRed: 0.30, green: 0.62, blue: 1.0, alpha: 1.0)
    accent.setFill()
    accent.setStroke()

    // 喇叭本体（梯形 + 矩形）
    let cone = NSBezierPath()
    cone.move(to: NSPoint(x: 330, y: 512))
    cone.line(to: NSPoint(x: 372, y: 512))
    cone.line(to: NSPoint(x: 432, y: 578))
    cone.line(to: NSPoint(x: 432, y: 474))
    cone.line(to: NSPoint(x: 372, y: 540))
    cone.line(to: NSPoint(x: 330, y: 540))
    cone.close()
    cone.fill()

    // 三道波纹
    for (i, r) in [70.0, 124.0, 178.0].enumerated() {
        let arc = NSBezierPath()
        arc.appendArc(withCenter: NSPoint(x: 440, y: 526), radius: CGFloat(r),
                      startAngle: -52, endAngle: 52, clockwise: false)
        arc.lineWidth = CGFloat(30 - i * 3)
        arc.lineCapStyle = .round
        NSColor(srgbRed: 0.30, green: 0.62, blue: 1.0, alpha: 1.0 - Double(i) * 0.14).setStroke()
        arc.stroke()
    }

    img.unlockFocus()
    return img
}

func writePNG(_ img: NSImage, size: Int, path: String) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                               isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: size, height: size)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    img.draw(in: NSRect(x: 0, y: 0, width: size, height: size))
    NSGraphicsContext.restoreGraphicsState()
    guard let data = rep.representation(using: .png, properties: [:]) else { return }
    try? data.write(to: URL(fileURLWithPath: path))
}

let img = makeImage()
writePNG(img, size: 1024, path: "\(outDir)/icon_1024.png")
writePNG(img, size: 512, path: "\(outDir)/icon_512.png")
print("done: \(outDir)/icon_1024.png")
