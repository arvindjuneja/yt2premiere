import SwiftUI
import AppKit

/// Makes the hosting window see-through so the backdrop can show what is behind it.
struct ClearWindow: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isOpaque = false
            window.backgroundColor = .clear
            window.titlebarAppearsTransparent = true
            window.isMovableByWindowBackground = true
        }
    }
    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ nsView: Probe, context: Context) {}
}

/// Blurs whatever is behind the window.
struct BehindWindowBlur: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.blendingMode = .behindWindow
        view.material = .fullScreenUI   // the lightest material: colours stay visible
        view.state = .active            // keep the effect when the window is inactive
        return view
    }
    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {}
}

/// The panel's backdrop: see-through glass in the window; the menu bar popover
/// already sits on the system's own glass.
struct FrostSurface: View {
    let menuBar: Bool
    @Environment(\.accessibilityReduceTransparency) private var solid
    @Environment(\.colorSchemeContrast) private var contrast
    var body: some View {
        ZStack {
            if solid || contrast == .increased {
                Color(nsColor: .windowBackgroundColor)
            } else if !menuBar {
                ClearWindow()
                if #available(macOS 26.0, *) {
                    // A partial blur keeps text readable; clear Liquid Glass on
                    // top adds the refraction and the lit edge.
                    BehindWindowBlur().opacity(0.6)
                    Color.clear.glassEffect(.clear, in: .rect)
                } else {
                    BehindWindowBlur()
                }
            }
        }.ignoresSafeArea().allowsHitTesting(false)
    }
}

struct TextAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.primary.opacity(hovering ? 1 : 0.72))
            .contentShape(Rectangle())
            .opacity(!enabled ? 0.42 : configuration.isPressed ? 0.55 : 1)
            .onHover { hovering = $0 }
    }
}

struct MainAction: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    let cancel: Bool
    @State private var hovering = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .frame(maxWidth: .infinity).frame(height: 40)
            .foregroundStyle(enabled && !cancel ? Color.white : Color.primary.opacity(enabled ? 1 : 0.5))
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(enabled && !cancel ? Color(red: 0.015, green: 0.37, blue: 0.94)
                          : Color.primary.opacity(0.09))
                    .brightness(configuration.isPressed ? -0.08 : hovering && enabled ? 0.035 : 0)
            }
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
