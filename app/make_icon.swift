// 畫 app 圖示：深色底、一條往上的線、右上角一顆通知紅點。
// 用法：swift make_icon.swift 輸出.png
import AppKit

let size = 1024
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
let ctx = NSGraphicsContext.current!.cgContext

// 底：圓角方塊（macOS 圖示留邊）
let inset: CGFloat = 100
let box = CGRect(x: inset, y: inset, width: CGFloat(size) - inset * 2, height: CGFloat(size) - inset * 2)
let shape = NSBezierPath(roundedRect: box, xRadius: 185, yRadius: 185)
ctx.saveGState()
shape.addClip()
let grad = NSGradient(colors: [NSColor(red: 0.07, green: 0.10, blue: 0.17, alpha: 1),
                               NSColor(red: 0.11, green: 0.17, blue: 0.27, alpha: 1)])!
grad.draw(in: box, angle: 90)

// 淡淡的橫格線
NSColor(white: 1, alpha: 0.07).setStroke()
for i in 1...3 {
    let y = box.minY + box.height * CGFloat(i) / 4
    let l = NSBezierPath()
    l.move(to: CGPoint(x: box.minX + 90, y: y))
    l.line(to: CGPoint(x: box.maxX - 90, y: y))
    l.lineWidth = 5
    l.stroke()
}

// 往上的線
let pts: [CGPoint] = [(0.14, 0.30), (0.30, 0.42), (0.44, 0.34), (0.60, 0.56), (0.72, 0.50), (0.86, 0.72)]
    .map { CGPoint(x: box.minX + box.width * $0.0, y: box.minY + box.height * $0.1) }
let green = NSColor(red: 0.25, green: 0.86, blue: 0.56, alpha: 1)

let area = NSBezierPath()
area.move(to: CGPoint(x: pts[0].x, y: box.minY))
pts.forEach { area.line(to: $0) }
area.line(to: CGPoint(x: pts.last!.x, y: box.minY))
area.close()
ctx.saveGState()
area.addClip()
NSGradient(colors: [green.withAlphaComponent(0.0), green.withAlphaComponent(0.28)])!
    .draw(in: box, angle: 90)
ctx.restoreGState()

let line = NSBezierPath()
line.move(to: pts[0])
pts.dropFirst().forEach { line.line(to: $0) }
line.lineWidth = 38
line.lineJoinStyle = .round
line.lineCapStyle = .round
green.setStroke()
line.stroke()
ctx.restoreGState()

// 通知紅點
let dotR: CGFloat = 78
let c = pts.last!
let dot = NSBezierPath(ovalIn: CGRect(x: c.x - dotR, y: c.y - dotR, width: dotR * 2, height: dotR * 2))
NSColor(red: 0.07, green: 0.10, blue: 0.17, alpha: 1).setStroke()
NSColor(red: 1.0, green: 0.36, blue: 0.33, alpha: 1).setFill()
dot.fill()
dot.lineWidth = 22
dot.stroke()

NSGraphicsContext.current = nil
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
