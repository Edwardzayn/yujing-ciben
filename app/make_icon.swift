// 生成 1024×1024 的应用图标 PNG：swift make_icon.swift <输出路径>
import Cocoa

let size: CGFloat = 1024
let out = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png"
let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size), pixelsHigh: Int(size),
                           bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                           colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// 词典红底 + 白色 “Aa” + 下划线（与网页版图标一致）
let rect = NSRect(x: 100, y: 100, width: 824, height: 824)
NSColor(red: 0.784, green: 0.196, blue: 0.122, alpha: 1).setFill()
NSBezierPath(roundedRect: rect, xRadius: 185, yRadius: 185).fill()

let font = NSFont(name: "Georgia-Bold", size: 470) ?? .boldSystemFont(ofSize: 470)
let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.white]
let s = "Aa" as NSString
let sz = s.size(withAttributes: attrs)
s.draw(at: NSPoint(x: (size - sz.width) / 2, y: 330), withAttributes: attrs)
NSColor(white: 1, alpha: 0.85).setFill()
NSBezierPath(rect: NSRect(x: 312, y: 250, width: 400, height: 34)).fill()

NSGraphicsContext.restoreGraphicsState()
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
