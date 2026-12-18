// 生成 AppIcon.png：青色圆角方块 + 白色仪表盘。用法：swift Tools/make-icon.swift [输出路径]
import AppKit

let outputPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "AppIcon.png"
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

let rect = NSRect(x: 64, y: 64, width: size - 128, height: size - 128)
let background = NSBezierPath(roundedRect: rect, xRadius: 200, yRadius: 200)
NSColor(red: 0.0, green: 0.5, blue: 0.5, alpha: 1).setFill()
background.fill()

let center = NSPoint(x: size / 2, y: size / 2)
let arc = NSBezierPath()
arc.appendArc(withCenter: center, radius: 260, startAngle: 135, endAngle: 405, clockwise: false)
arc.lineWidth = 72
arc.lineCapStyle = .round
NSColor.white.setStroke()
arc.stroke()

let needle = NSBezierPath()
needle.move(to: center)
needle.line(to: NSPoint(x: center.x + 190, y: center.y + 140))
needle.lineWidth = 72
needle.lineCapStyle = .round
needle.stroke()

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:]) else {
    fputs("图标生成失败\n", stderr)
    exit(1)
}
try png.write(to: URL(fileURLWithPath: outputPath))
print("图标已生成：\(outputPath)")
