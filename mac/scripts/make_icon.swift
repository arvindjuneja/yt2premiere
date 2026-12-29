// Renders the app icon: usage  swift make_icon.swift <output.png>
import AppKit

let side = 1024
let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
    samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)

// Rounded tile with a diagonal indigo-to-cyan gradient.
let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824),
                        xRadius: 186, yRadius: 186)
NSGradient(colors: [
    NSColor(srgbRed: 0.36, green: 0.24, blue: 0.94, alpha: 1),
    NSColor(srgbRed: 0.16, green: 0.47, blue: 1.00, alpha: 1),
    NSColor(srgbRed: 0.20, green: 0.80, blue: 0.98, alpha: 1),
])!.draw(in: tile, angle: -55)

// Soft highlight across the top half, for a glassy look.
tile.addClip()
NSGradient(colors: [NSColor.white.withAlphaComponent(0.28), NSColor.white.withAlphaComponent(0)])!
    .draw(in: NSRect(x: 100, y: 512, width: 824, height: 412), angle: -90)

// White "download to line" glyph, drawn by hand so it never depends on a font.
NSColor.white.setStroke()
NSColor.white.setFill()
let arrow = NSBezierPath()
arrow.lineWidth = 64
arrow.lineCapStyle = .round
arrow.lineJoinStyle = .round
arrow.move(to: NSPoint(x: 512, y: 730))
arrow.line(to: NSPoint(x: 512, y: 430))
arrow.move(to: NSPoint(x: 372, y: 560))
arrow.line(to: NSPoint(x: 512, y: 420))
arrow.line(to: NSPoint(x: 652, y: 560))
arrow.move(to: NSPoint(x: 342, y: 300))
arrow.line(to: NSPoint(x: 682, y: 300))
arrow.stroke()

NSGraphicsContext.current?.flushGraphics()
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
