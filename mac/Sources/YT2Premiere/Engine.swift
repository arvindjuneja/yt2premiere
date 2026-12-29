import AppKit
import Combine
import DownloadKit
import FrostCore
import FrostUI
import ServiceManagement

/// Connects the Frost panel to the real work: yt-dlp downloads, ffmpeg
/// conversion, browser cookies, saved settings and yt-dlp updates.
@MainActor
final class Engine {
    static let shared = Engine()

    let model = FrostModel()

    private enum Keys {
        static let quality = "quality"
        static let preferH264 = "preferH264"
        static let cookies = "cookies"
        static let outputDir = "outputDir"
    }

    private let defaults = UserDefaults.standard
    private var observers = Set<AnyCancellable>()
    private var lastFile: URL?
    private var isUpdating = false
    private var queue: QueueRunner!
    /// Found by `prepare` before the first clip of a request.
    private var tools: Toolchain?
    private var extensionServer: ExtensionServer?
    /// YouTube cookies handed over by the browser extension, kept only while
    /// the app runs. Used when "Browser cookies" is Off.
    private let extensionCookies = SessionCookies(directory: Tools.appSupport)

    private init() {
        queue = QueueRunner(
            model: model,
            prepare: { [weak self] in await self?.prepare() },
            download: { [weak self] clip, options, run, scope in
                await self?.download(clip, options: options, run: run, scope: scope) ?? .cancelled
            })

        model.qualities = Quality.all
        model.browsers = Self.detectedBrowsers() + ["Safari"]
        model.options = loadOptions()
        model.launchAtLogin = SMAppService.mainApp.status == .enabled
        model.authorLink = ("@ajuneja", URL(string: "https://instagram.com/ajuneja")!)

        // Remember every change to the options for the next launch.
        model.$options.dropFirst().sink { [weak self] in self?.save($0) }.store(in: &observers)

        model.onRun = { [weak self] request in self?.queue.enqueue(request) }
        model.onAdded = { [weak self] clips in self?.loadArtwork(for: clips) }
        model.onCancel = { [weak self] run in self?.queue.cancel(run) }
        model.onUpdate = { [weak self] in Task { await self?.updateYtDlp() } }
        model.onReveal = { [weak self] folder in self?.reveal(folder) }
        model.onChooseFolder = { [weak self] in self?.chooseFolder() }
        model.onLoginChange = { [weak self] enabled in self?.setLaunchAtLogin(enabled) }

        extensionCookies.forget()  // never carry a sign-in over from a previous launch
        let server = ExtensionServer { [weak self] submission in
            self?.receive(submission) ?? ["error": "app is shutting down"]
        }
        let port = server.port
        server.start { [weak self] _ in
            // Usually another copy of the app, native or Python, has the port.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.model.notice =
                        "The browser extension can't reach the app: port \(port) is in use."
                }
            }
        }
        extensionServer = server

        Task { await refreshVersion() }
    }

    // MARK: Browser extension

    /// Links (and optionally the YouTube sign-in) sent by the browser extension.
    private func receive(_ submission: ExtensionServer.Submission) -> [String: Any] {
        let cookiesSaved = submission.cookies.map { extensionCookies.store($0) } ?? false

        let added = model.add(submission.urls.joined(separator: "\n"))
        if submission.start, !model.batch.busy {
            if model.batch.paused.isEmpty {
                if !model.batch.queued.isEmpty { model.submit() }
            } else if cookiesSaved, model.options.cookies == "Off" {
                // The sign-in YouTube asked for has just arrived: carry on.
                model.resumePaused()
            }
        }
        return [
            "ok": true,
            "added": added,
            "total": model.batch.items.count,
            "downloading": model.batch.busy,
            "cookies": cookiesSaved,
        ]
    }

    /// Before the app exits: stop every child process and wait for it, then
    /// delete the cookies (yt-dlp writes its cookie file back on exit).
    func shutDown() {
        ProcessRunner.terminateAll()
        extensionCookies.forget()
    }

    // MARK: Settings

    /// Installed browsers, most reliable for cookie reading first. Safari is
    /// appended separately: it works only with Full Disk Access.
    private static func detectedBrowsers() -> [String] {
        let base = NSHomeDirectory() + "/Library/Application Support/"
        let known = [
            ("Firefox", "Firefox/Profiles"),
            ("Chrome", "Google/Chrome"),
            ("Edge", "Microsoft Edge"),
            ("Brave", "BraveSoftware/Brave-Browser"),
        ]
        return known.filter { _, dir in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: base + dir, isDirectory: &isDir) && isDir.boolValue
        }.map(\.0)
    }

    private func loadOptions() -> ExportOptions {
        var options = ExportOptions()
        if let quality = defaults.string(forKey: Keys.quality), Quality.all.contains(quality) {
            options.quality = quality
        }
        if let prefer = defaults.object(forKey: Keys.preferH264) as? Bool { options.preferH264 = prefer }
        if let cookies = defaults.string(forKey: Keys.cookies), model.browsers.contains(cookies) {
            options.cookies = cookies
        }
        var isDir: ObjCBool = false
        if let saved = defaults.string(forKey: Keys.outputDir),
           FileManager.default.fileExists(atPath: saved, isDirectory: &isDir), isDir.boolValue {
            options.folder = URL(fileURLWithPath: saved, isDirectory: true)
        }
        return options
    }

    private func save(_ options: ExportOptions) {
        defaults.set(options.quality, forKey: Keys.quality)
        defaults.set(options.preferH264, forKey: Keys.preferH264)
        defaults.set(options.cookies, forKey: Keys.cookies)
        defaults.set(options.folder.path, forKey: Keys.outputDir)
    }

    private func chooseFolder() {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.directoryURL = model.options.folder
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { model.options.folder = url }
    }

    private func reveal(_ folder: URL) {
        if let lastFile, FileManager.default.fileExists(atPath: lastFile.path) {
            NSWorkspace.shared.activateFileViewerSelecting([lastFile])
        } else {
            NSWorkspace.shared.open(folder)
        }
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            model.notice = "Couldn't change the login item: \(error.localizedDescription)"
        }
        model.launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: Queue

    /// Make sure yt-dlp and ffmpeg are there before a request starts.
    private func prepare() async -> QueueRunner.NotReady? {
        // An update replaces yt-dlp's folder; don't start in the middle of it.
        while isUpdating { try? await Task.sleep(for: .milliseconds(200)) }
        if Tools.find("yt-dlp") == nil {
            model.notice = "Downloading yt-dlp…"
            try? await installYtDlp()
            await refreshVersion()
            model.notice = nil
        }
        guard let ytdlp = Tools.find("yt-dlp") else {
            return .init(reason: "yt-dlp is not installed",
                         notice: "yt-dlp couldn't be downloaded. Check your connection and retry.")
        }
        guard let ffmpeg = Tools.find("ffmpeg"), let ffprobe = Tools.find("ffprobe") else {
            return .init(reason: "ffmpeg is missing",
                         notice: "Install ffmpeg with Homebrew:  brew install ffmpeg")
        }
        tools = Toolchain(ytdlp: ytdlp, ffmpeg: ffmpeg, ffprobe: ffprobe,
                          environment: Tools.childEnvironment,
                          extraArguments: Tools.jsRuntimeArguments ?? [])
        return nil
    }

    private func download(_ clip: Clip, options: ExportOptions, run token: UUID,
                          scope: RunScope) async -> Downloader.Outcome {
        guard let tools else { return .failed("yt-dlp is not installed") }
        let cookies = options.cookies == "Off" ? extensionCookies.lend() : nil
        defer { if let cookies { try? FileManager.default.removeItem(at: cookies) } }
        let job = Downloader.Job(clip, options: options, cookieFile: cookies)
        let id = clip.id
        let model = model

        let outcome = await Downloader(tools: tools).download(job, scope: scope) { event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard model.batch.run == token else { return }
                    switch event {
                    case .title(let title):
                        model.describe(id, title: title)
                    case .progress(let value):
                        model.report(id, run: token, status: .working(value))
                    case .converting(let what, let title):
                        model.notice = "Converting \(what) of “\(title)” for Premiere…"
                        model.report(id, run: token, status: .working(0))
                    case .converted:
                        model.notice = nil
                    }
                }
            }
        }
        if case .saved(let file) = outcome { lastFile = file }
        return outcome
    }

    // MARK: Titles and thumbnails

    private struct OEmbed: Decodable { let title: String }

    /// Name and illustrate clips as soon as they are added, before any
    /// download starts. Best effort: a failure leaves the short link as the title.
    private func loadArtwork(for clips: [Clip]) {
        for clip in clips {
            let id = clip.id
            if model.thumbnails[id] == nil,
               let url = URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg") {
                Task {
                    guard let (data, response) = try? await URLSession.shared.data(from: url),
                          (response as? HTTPURLResponse)?.statusCode == 200,
                          let image = NSImage(data: data) else { return }
                    model.describe(id, thumbnail: image)
                }
            }

            var endpoint = URLComponents(string: "https://www.youtube.com/oembed")!
            endpoint.queryItems = [
                URLQueryItem(name: "url", value: clip.url.absoluteString),
                URLQueryItem(name: "format", value: "json"),
            ]
            guard let request = endpoint.url else { continue }
            Task {
                guard let (data, response) = try? await URLSession.shared.data(from: request),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let info = try? JSONDecoder().decode(OEmbed.self, from: data) else { return }
                model.describe(id, title: info.title)
            }
        }
    }

    // MARK: yt-dlp upkeep

    private func refreshVersion() async {
        guard let ytdlp = Tools.find("yt-dlp"),
              let result = try? await ProcessRunner(environment: Tools.childEnvironment)
                .run(ytdlp, ["--version"]),
              result.status == 0, let line = result.lines.first else {
            model.version = "not installed"
            model.updateAvailable = true
            return
        }
        let version = line.trimmingCharacters(in: .whitespaces)
        model.version = version
        model.updateAvailable = Self.isStale(version)
    }

    /// yt-dlp versions are dates; YouTube breaks builds older than a couple of months.
    private static func isStale(_ version: String) -> Bool {
        let parts = version.split(separator: ".").prefix(3).compactMap { Int($0) }
        guard parts.count == 3,
              let built = Calendar(identifier: .gregorian).date(
                from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else { return false }
        return Date().timeIntervalSince(built) > 60 * 86_400
    }

    private func updateYtDlp() async {
        guard !isUpdating, !model.batch.busy else { return }
        isUpdating = true
        defer { isUpdating = false }

        model.notice = "Updating yt-dlp…"
        do {
            try await installYtDlp()
            await refreshVersion()
            model.notice = "yt-dlp updated to \(model.version)."
        } catch {
            model.notice = "Couldn't update yt-dlp: \(error.localizedDescription)"
        }
    }

    /// Download the latest official yt-dlp build into the app's own folder.
    private func installYtDlp() async throws {
        let source = URL(string: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos.zip")!
        let (archive, response) = try await URLSession.shared.download(from: source)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: Tools.managedBin, withIntermediateDirectories: true)
        let staging = Tools.managedBin.appendingPathComponent("yt-dlp-dist.new", isDirectory: true)
        try? fm.removeItem(at: staging)

        let unzip = try await ProcessRunner(environment: Tools.childEnvironment).run(
            URL(fileURLWithPath: "/usr/bin/ditto"), ["-x", "-k", archive.path, staging.path])
        try? fm.removeItem(at: archive)
        guard unzip.status == 0,
              fm.isExecutableFile(atPath: staging.appendingPathComponent("yt-dlp_macos").path) else {
            try? fm.removeItem(at: staging)
            throw CocoaError(.fileReadCorruptFile)
        }

        // Swap the new build in only once it is complete.
        try? fm.removeItem(at: Tools.managedYtDlpDir)
        try fm.moveItem(at: staging, to: Tools.managedYtDlpDir)
    }
}
