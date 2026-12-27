// Draws assets/Rakta.icns: a red drop on a dark tile. Run: swift scripts/icon.swift
import AppKit

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Rakta.iconset")
try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = size * scale, s = CGFloat(px)
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        let tile = NSBezierPath(roundedRect: NSRect(x: s * 0.1, y: s * 0.1, width: s * 0.8, height: s * 0.8), xRadius: s * 0.18, yRadius: s * 0.18)
        NSGradient(starting: NSColor(white: 0.17, alpha: 1), ending: NSColor(white: 0.07, alpha: 1))!.draw(in: tile, angle: -90)
        let drop = NSBezierPath()
        drop.move(to: NSPoint(x: s * 0.5, y: s * 0.78))
        drop.curve(to: NSPoint(x: s * 0.5, y: s * 0.24), controlPoint1: NSPoint(x: s * 0.56, y: s * 0.64), controlPoint2: NSPoint(x: s * 0.86, y: s * 0.26))
        drop.curve(to: NSPoint(x: s * 0.5, y: s * 0.78), controlPoint1: NSPoint(x: s * 0.14, y: s * 0.26), controlPoint2: NSPoint(x: s * 0.44, y: s * 0.64))
        NSGradient(starting: NSColor(red: 1, green: 0.36, blue: 0.38, alpha: 1), ending: NSColor(red: 0.72, green: 0.07, blue: 0.16, alpha: 1))!.draw(in: drop, angle: -90)
        try! rep.representation(using: .png, properties: [:])!.write(to: folder.appendingPathComponent("icon_\(size)x\(size)\(scale == 2 ? "@2x" : "").png"))
    }
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
tool.arguments = ["-c", "icns", folder.path, "-o", "assets/Rakta.icns"]
try! tool.run(); tool.waitUntilExit()
