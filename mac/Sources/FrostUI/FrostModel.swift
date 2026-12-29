import AppKit
import Combine
import FrostCore

public struct ExportOptions {
    public var quality = "1080p Full HD"
    public var preferH264 = true
    public var cookies = "Off"
    public var folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        ?? FileManager.default.homeDirectoryForCurrentUser
    public init() {}
}

@MainActor
public final class FrostModel: ObservableObject {
    @Published public var text = "" {
        didSet { links = Links.parse(text) }
    }
    @Published public private(set) var links = [Clip]()
    @Published public private(set) var batch = Batch()
    @Published public var options = ExportOptions()
    @Published public var thumbnails = [String: NSImage]()
    @Published public var version = ""
    @Published public var updateAvailable = false
    @Published public var launchAtLogin = false
    @Published public var notice: String?
    /// Optional credit shown at the right of the footer; opens in the browser.
    @Published public var authorLink: (label: String, url: URL)?
    @Published public var qualities = ["480p SD", "720p HD", "1080p Full HD", "1440p QHD", "2160p 4K"]
    @Published public var browsers = ["Firefox", "Chrome", "Safari"]

    public struct Request {
        public let run: UUID
        public let clips: [Clip]
        public let options: ExportOptions
    }

    public var onRun: ((Request) -> Void)?
    public var onCancel: ((UUID) -> Void)?
    public var onUpdate: (() -> Void)?
    public var onLoginChange: ((Bool) -> Void)?
    public var onChooseFolder: (() -> Void)?
    public var onReveal: ((URL) -> Void)?
    public var onShowWindow: (() -> Void)?
    /// Called with the clips a paste, drop or the link field just added, so the
    /// host can look up their titles and thumbnails.
    public var onAdded: (([Clip]) -> Void)?
    public var scenarios: [(name: String, action: () -> Void)] = []

    public init() {}
    public var signInBrowser: String? {
        options.cookies == "Off" ? browsers.first : options.cookies
    }

    /// Links typed into the field that are not in the list yet.
    private var freshLinks: Int {
        let known = Set(batch.items.map(\.id))
        return links.filter { !known.contains($0.id) }.count
    }
    /// What the start button would begin: queued clips plus the field's new links.
    private var startable: Int { batch.queued.count + freshLinks }

    public var canSubmit: Bool {
        if batch.busy { return onCancel != nil }
        if !batch.paused.isEmpty { return onRun != nil && signInBrowser != nil }
        if startable > 0 || !batch.failed.isEmpty { return onRun != nil }
        return batch.complete
    }
    public var primary: String {
        if batch.busy { return onCancel == nil ? "Downloading…" : "Cancel downloads" }
        if !batch.paused.isEmpty {
            guard let browser = signInBrowser else { return "Select a browser" }
            return "Retry with \(browser) cookies"
        }
        if startable > 0 {
            return startable == 1 ? "Download 1 video" : "Download \(startable) videos"
        }
        if !batch.failed.isEmpty {
            let n = batch.failed.count
            return n == 1 ? "Retry 1 download" : "Retry \(n) downloads"
        }
        return batch.complete ? "Show in Finder" : "Download for Premiere"
    }
    public func submit() {
        guard canSubmit else { return }
        notice = nil
        if batch.busy {
            let previous = batch.run
            batch.cancel()
            onCancel?(previous)
            return
        }
        addFromField()
        if !batch.paused.isEmpty {
            guard let browser = signInBrowser else { return }
            // Consent is scoped to this request: the saved option stays as it is.
            var temporary = options
            temporary.cookies = browser
            let jobs = batch.retry(batch.paused + batch.queued)
            dispatch(jobs, temporary)
        } else if !batch.queued.isEmpty {
            dispatch(batch.retry(batch.queued))
        } else if !batch.failed.isEmpty {
            retry(batch.failed)
        } else if batch.complete {
            if let onReveal { onReveal(options.folder) }
            else { NSWorkspace.shared.open(options.folder) }
        }
    }

    /// Options that apply to one run only (e.g. cookies allowed for a retry).
    private var runOverride: (run: UUID, options: ExportOptions)?

    private func dispatch(_ jobs: [Clip], _ override: ExportOptions? = nil) {
        guard !jobs.isEmpty else { return }
        if let override { runOverride = (batch.run, override) }
        // Clips that join a run later download the same way as the rest of it.
        let active = runOverride.flatMap { $0.run == batch.run ? $0.options : nil }
        onRun?(Request(run: batch.run, clips: jobs, options: active ?? options))
    }

    /// Start the clips that wait for a sign-in again with the saved options,
    /// e.g. once the browser extension has handed over cookies.
    public func resumePaused() {
        guard onRun != nil, !batch.busy, !batch.paused.isEmpty else { return }
        notice = nil
        dispatch(batch.retry(batch.paused + batch.queued))
    }

    public func retry(_ subset: [Clip]) {
        guard onRun != nil, !batch.busy else { return }
        let allowed = Set(batch.failed.map(\.id))
        let jobs = batch.retry(subset.filter { allowed.contains($0.id) })
        dispatch(jobs)
    }

    public func report(_ id: String, run: UUID, status: Clip.Status,
                       title: String? = nil, thumbnail: NSImage? = nil) {
        guard run == batch.run else { return }
        if let thumbnail { thumbnails[id] = thumbnail }
        batch.update(id, run: run, status: status, title: title)
    }

    /// Name or illustrate a clip at any time, whatever its status.
    public func describe(_ id: String, title: String? = nil, thumbnail: NSImage? = nil) {
        if let thumbnail { thumbnails[id] = thumbnail }
        if let title { batch.describe(id, title: title) }
    }

    /// Add every new YouTube link found in `source`. While downloads run, the
    /// new clips join them straight away. Returns how many were added.
    @discardableResult public func add(_ source: String) -> Int {
        let known = Set(batch.items.map(\.id))
        let joining = batch.add(source)
        let added = batch.items.filter { !known.contains($0.id) }
        guard !added.isEmpty else { return 0 }
        onAdded?(added)
        dispatch(joining)
        return added.count
    }

    /// Move the links typed into the field into the list.
    public func addFromField() {
        let typed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        if links.isEmpty {
            notice = "No YouTube links found in that text."
            return
        }
        if add(text) == 0 { notice = "Already in the list." }
        text = ""
    }

    public func remove(_ clip: Clip) {
        batch.remove(clip.id)
    }

    public func clear() {
        guard !batch.busy else { return }
        batch.clear()
        notice = nil
    }

    func paste() {
        guard let raw = NSPasteboard.general.string(forType: .string),
              !raw.isEmpty else { notice = "No text on the clipboard."; return }
        guard !Links.parse(raw).isEmpty else {
            notice = "No YouTube links on the clipboard."
            return
        }
        notice = add(raw) == 0 ? "Already in the list." : nil
    }

    func chooseFolder() {
        if let onChooseFolder { onChooseFolder(); return }
        let panel = NSOpenPanel()
        panel.directoryURL = options.folder
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { options.folder = url }
    }
}
