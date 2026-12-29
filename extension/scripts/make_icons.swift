// Renders the extension icons: usage  swift make_icons.swift <output folder>
// Same look as mac/scripts/make_icon.swift, with a bolder glyph and no margin
// so it stays readable in the toolbar.
import AppKit

for side in [16, 32, 48, 128] {
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let scale = NSAffineTransform()
    scale.scale(by: CGFloat(side) / 128)
    scale.concat()

    let tile = NSBezierPath(roundedRect: NSRect(x: 4, y: 4, width: 120, height: 120), xRadius: 28, yRadius: 28)
    NSGradient(colors: [
        NSColor(srgbRed: 0.36, green: 0.24, blue: 0.94, alpha: 1),
        NSColor(srgbRed: 0.16, green: 0.47, blue: 1.00, alpha: 1),
        NSColor(srgbRed: 0.20, green: 0.80, blue: 0.98, alpha: 1),
    ])!.draw(in: tile, angle: -55)

    NSColor.white.setStroke()
    let arrow = NSBezierPath()
    arrow.lineWidth = side <= 32 ? 14 : 11
    arrow.lineCapStyle = .round
    arrow.lineJoinStyle = .round
    arrow.move(to: NSPoint(x: 64, y: 102))
    arrow.line(to: NSPoint(x: 64, y: 52))
    arrow.move(to: NSPoint(x: 40, y: 74))
    arrow.line(to: NSPoint(x: 64, y: 50))
    arrow.line(to: NSPoint(x: 88, y: 74))
    arrow.move(to: NSPoint(x: 36, y: 27))
    arrow.line(to: NSPoint(x: 92, y: 27))
    arrow.stroke()

    NSGraphicsContext.current?.flushGraphics()
    let file = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("icon-\(side).png")
    try! rep.representation(using: .png, properties: [:])!.write(to: file)
}
