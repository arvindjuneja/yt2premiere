import AppKit
import FrostCore
import FrostUI
import SwiftUI

/// Sample states for README screenshots. `--demo` opens a light and a dark
/// window filled with made-up videos and drawn thumbnails; nothing is downloaded.
@MainActor
enum Demo {
    private static var windows: [NSWindow] = []

    private static let samples = [
        ("alpine00001", "Alpine light"),
        ("atlantic002", "Atlantic swell"),
        ("dunes000003", "Dunes at dusk"),
    ]

    static func show() {
        // Light window: three videos listed and ready to start.
        let ready = makeModel()
        ready.onRun = { _ in }
        fill(ready, count: 3)

        // Dark window: YouTube asked for a sign-in, cookies retry on offer.
        let paused = makeModel()
        paused.onRun = { [weak paused] request in
            for clip in request.clips {
                paused?.report(clip.id, run: request.run, status: .signIn)
            }
        }
        fill(paused, count: 2)
        paused.submit()

        guard let screen = NSScreen.main?.frame else { return }
        let top = screen.midY + 230
        windows = [
            window(for: ready, dark: false, topLeft: NSPoint(x: screen.midX - 412 - 16, y: top)),
            window(for: paused, dark: true, topLeft: NSPoint(x: screen.midX + 16, y: top)),
        ]
        NSApp.activate(ignoringOtherApps: true)
    }

    private static func makeModel() -> FrostModel {
        let model = FrostModel()
        model.qualities = ["Best available (up to 4K)", "1080p Full HD", "720p HD", "480p SD", "Audio only (MP3)"]
        model.browsers = ["Firefox", "Chrome", "Safari"]
        model.version = "2026.12.12"
        model.authorLink = ("@ajuneja", URL(string: "https://instagram.com/ajuneja")!)
        return model
    }

    private static func fill(_ model: FrostModel, count: Int) {
        let chosen = samples.prefix(count)
        model.add(chosen.map { "youtu.be/" + $0.0 }.joined(separator: "\n"))
        for (index, sample) in chosen.enumerated() {
            model.describe(sample.0, title: sample.1, thumbnail: artwork(index))
        }
    }

    private static func window(for model: FrostModel, dark: Bool, topLeft: NSPoint) -> NSWindow {
        let panel = NSHostingView(rootView: FrostPanel(model: model))
        panel.safeAreaRegions = []
        let window = NSWindow(
            contentRect: .zero,
            styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.contentView = panel
        window.titleVisibility = .hidden
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.layoutIfNeeded()
        window.setFrameTopLeftPoint(topLeft)
        window.makeKeyAndOrderFront(nil)
        return window
    }

    /// A small drawn landscape: a sky gradient with layered ridges.
    private static func artwork(_ index: Int) -> NSImage {
        typealias RGB = (CGFloat, CGFloat, CGFloat)
        let palettes: [(sky: [RGB], ridges: [RGB])] = [
            (sky: [(1.00, 0.80, 0.66), (0.80, 0.70, 0.90)],
             ridges: [(0.62, 0.55, 0.80), (0.42, 0.38, 0.66), (0.24, 0.22, 0.46)]),
            (sky: [(0.98, 0.86, 0.80), (0.62, 0.80, 0.90)],
             ridges: [(0.30, 0.62, 0.72), (0.16, 0.46, 0.60), (0.08, 0.30, 0.46)]),
            (sky: [(1.00, 0.72, 0.42), (0.96, 0.50, 0.44)],
             ridges: [(0.90, 0.52, 0.30), (0.72, 0.36, 0.26), (0.46, 0.22, 0.24)]),
        ]
        let palette = palettes[index % palettes.count]
        let size = NSSize(width: 176, height: 96)

        return NSImage(size: size, flipped: false) { rect in
            func color(_ c: RGB) -> NSColor { NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1) }
            NSGradient(colors: palette.sky.map(color))?.draw(in: rect, angle: 90)

            for (layer, ridge) in palette.ridges.enumerated() {
                let base = rect.height * (0.58 - CGFloat(layer) * 0.17)
                let swing = rect.height * (0.16 - CGFloat(layer) * 0.035)
                let path = NSBezierPath()
                path.move(to: NSPoint(x: 0, y: 0))
                var x: CGFloat = 0
                while x <= rect.width {
                    let t = x / rect.width * .pi * 2
                    let wave = sin(t * (1.3 + CGFloat(layer) * 0.8) + CGFloat(index * 2 + layer))
                        + 0.5 * sin(t * 3.1 + CGFloat(layer * 3 + index))
                    path.line(to: NSPoint(x: x, y: base + wave * swing))
                    x += 2
                }
                path.line(to: NSPoint(x: rect.width, y: 0))
                path.close()
                color(ridge).setFill()
                path.fill()
            }
            return true
        }
    }
}
