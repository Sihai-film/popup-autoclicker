// 生成 App 图标：蓝色圆底 + 白色鼠标箭头（和 Windows 版同一个图案）
// 用法：swift MakeIcon.swift <输出的 .iconset 文件夹>
import Cocoa

let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.iconset"
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func draw(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px) / 24.0
    NSColor(calibratedRed: 37/255, green: 99/255, blue: 235/255, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: 0.5*s, y: 0.5*s, width: 23*s, height: 23*s)).fill()
    let pts: [(CGFloat, CGFloat)] = [(8,5), (8,19), (11.5,15.5), (14,21), (16.2,20), (13.8,14.6), (18.5,14.6)]
    let p = NSBezierPath()
    for (i, q) in pts.enumerated() {
        let pt = NSPoint(x: q.0 * s, y: CGFloat(px) - q.1 * s)   // 翻转 y 轴
        if i == 0 { p.move(to: pt) } else { p.line(to: pt) }
    }
    p.close()
    NSColor.white.setFill()
    p.fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! draw(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! draw(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
