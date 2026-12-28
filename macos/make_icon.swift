// 生成应用图标 LocSim.icns：蓝色圆角方块 + 白色定位图钉
import AppKit

let outDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
let iconset = URL(fileURLWithPath: outDir).appendingPathComponent("LocSim.iconset")
try? FileManager.default.removeItem(at: iconset)
try! FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

func render(_ px: Int) -> NSImage {
    let size = NSSize(width: px, height: px)
    let img = NSImage(size: size)
    img.lockFocus()
    let rect = NSRect(origin: .zero, size: size)
    let radius = CGFloat(px) * 0.225
    let path = NSBezierPath(roundedRect: rect.insetBy(dx: CGFloat(px) * 0.03, dy: CGFloat(px) * 0.03),
                            xRadius: radius, yRadius: radius)
    let gradient = NSGradient(colors: [
        NSColor(srgbRed: 0.12, green: 0.52, blue: 0.98, alpha: 1),
        NSColor(srgbRed: 0.05, green: 0.32, blue: 0.82, alpha: 1),
    ])!
    gradient.draw(in: path, angle: -90)

    if let symbol = NSImage(systemSymbolName: "mappin.and.ellipse", accessibilityDescription: nil) {
        let cfg = NSImage.SymbolConfiguration(pointSize: CGFloat(px) * 0.46, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(hierarchicalColor: .white))
        if let tinted = symbol.withSymbolConfiguration(cfg) {
            let s = tinted.size
            let target = NSRect(x: (CGFloat(px) - s.width) / 2,
                                y: (CGFloat(px) - s.height) / 2,
                                width: s.width, height: s.height)
            tinted.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
        }
    }
    img.unlockFocus()
    return img
}

let entries: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]
for (name, px) in entries {
    let img = render(px)
    guard let tiff = img.tiffRepresentation,
          let rep = NSBitmapImageRep(data: tiff),
          let png = rep.representation(using: .png, properties: [:]) else { continue }
    try! png.write(to: iconset.appendingPathComponent(name))
}
print("iconset written: \(iconset.path)")
