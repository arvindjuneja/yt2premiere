import AppKit
import FrostUI
import SwiftUI

@main
@MainActor
struct YT2PremiereApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = Engine.shared.model

    var body: some Scene {
        MenuBarExtra {
            FrostPanel(model: model, menuBar: true)
        } label: {
            // Filled while downloads run, so progress is visible at a glance.
            Image(systemName: model.batch.busy ? "arrow.down.circle.fill" : "arrow.down.to.line")
                .accessibilityLabel("YT → Premiere")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow?
    private var signalSources: [DispatchSourceSignal] = []

    /// Launch options:
    ///   --window         also open the panel as a regular window
    ///   --queue <text>   queue every YouTube link found in <text> and start
    ///   --demo           open sample windows for screenshots (no downloads)
    func applicationDidFinishLaunching(_ notification: Notification) {
        cleanUpOnSignals()
        let model = Engine.shared.model
        model.onShowWindow = { [weak self] in self?.showWindow() }

        let args = CommandLine.arguments
        if args.contains("--demo") { Demo.show() }
        if args.contains("--window") { showWindow() }
        if let flag = args.firstIndex(of: "--queue"), args.indices.contains(flag + 1) {
            model.text = args[flag + 1]
            model.submit()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Engine.shared.shutDown()
    }

    /// A plain `kill` skips applicationWillTerminate, so
    /// downloads would keep running and the session cookies would stay on disk.
    private func cleanUpOnSignals() {
        for number in [SIGTERM, SIGINT, SIGHUP] {
            signal(number, SIG_IGN)  // the source below takes over
            let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { Engine.shared.shutDown() }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func showWindow() {
        if window == nil {
            let panel = NSHostingView(rootView: FrostPanel(model: Engine.shared.model))
            // No title-bar inset: the link field sits beside the traffic lights,
            // and the window is exactly as tall as the panel.
            panel.safeAreaRegions = []
            let window = NSWindow(
                contentRect: .zero,
                styleMask: [.titled, .closable, .miniaturizable, .fullSizeContentView],
                backing: .buffered, defer: false)
            window.contentView = panel
            window.title = "YT → Premiere"
            window.titleVisibility = .hidden
            window.isReleasedWhenClosed = false
            window.center()
            self.window = window
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}
