import AppKit
import Combine
import FrostCore
import FrostUI
import ServiceManagement

/// Connects the Frost panel to the real work: yt-dlp downloads, ffmpeg
/// conversion, browser cookies, saved settings and yt-dlp updates.
@MainActor
final class Engine {
    static let shared = Engine()

    let model = FrostModel()

    private static let audioOnly = "Audio only (MP3)"
    private static let qualities = [
        "Best available (up to 4K)", "1080p Full HD", "720p HD", "480p SD", audioOnly,
    ]
    private static let heights = ["1080p Full HD": 1080, "720p HD": 720, "480p SD": 480]

    private enum Keys {
        static let quality = "quality"
        static let preferH264 = "preferH264"
        static let cookies = "cookies"
        static let outputDir = "outputDir"
    }

    private let defaults = UserDefaults.standard
    private var observers = Set<AnyCancellable>()
    private var runner: ProcessRunner?
    private var lastFile: URL?
    private var isUpdating = false
    /// The request being worked on (and everything queued behind it).
    private var pipeline: Task<Void, Never>?

    private init() {
        model.qualities = Self.qualities
        model.browsers = Self.detectedBrowsers() + ["Safari"]
        model.options = loadOptions()
        model.launchAtLogin = SMAppService.mainApp.status == .enabled
        model.authorLink = ("@ajuneja", URL(string: "https://instagram.com/ajuneja")!)

        // Remember every change to the options for the next launch.
        model.$options.dropFirst().sink { [weak self] in self?.save($0) }.store(in: &observers)

        model.onRun = { [weak self] request in self?.enqueue(request) }
        model.onAdded = { [weak self] clips in self?.loadArtwork(for: clips) }
        model.onCancel = { [weak self] _ in self?.runner?.cancel() }
        model.onUpdate = { [weak self] in Task { await self?.updateYtDlp() } }
        model.onReveal = { [weak self] folder in self?.reveal(folder) }
        model.onChooseFolder = { [weak self] in self?.chooseFolder() }
        model.onLoginChange = { [weak self] enabled in self?.setLaunchAtLogin(enabled) }

        Task { await refreshVersion() }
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
        if let quality = defaults.string(forKey: Keys.quality), Self.qualities.contains(quality) {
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

    private enum Outcome {
        case saved
        case signIn
        /// A problem every remaining clip would hit too (e.g. unreadable cookies).
        case failedForAll(String)
        case failed(String)
    }

    /// Links added while downloads run arrive as extra requests; they are
    /// worked through one after another, never in parallel.
    private func enqueue(_ request: FrostModel.Request) {
        let previous = pipeline
        pipeline = Task { [weak self] in
            await previous?.value
            await self?.run(request)
        }
    }

    private func run(_ request: FrostModel.Request) async {
        let token = request.run
        let clips = request.clips

        func finish(from index: Int, as status: Clip.Status) {
            for clip in clips[index...] { model.report(clip.id, run: token, status: status) }
        }

        if Tools.find("yt-dlp") == nil {
            model.notice = "Downloading yt-dlp…"
            try? await installYtDlp()
            await refreshVersion()
            model.notice = nil
        }
        guard let ytdlp = Tools.find("yt-dlp") else {
            finish(from: 0, as: .failed("yt-dlp is not installed"))
            model.notice = "yt-dlp couldn't be downloaded. Check your connection and retry."
            return
        }
        guard let ffmpeg = Tools.find("ffmpeg"), Tools.find("ffprobe") != nil else {
            finish(from: 0, as: .failed("ffmpeg is missing"))
            model.notice = "Install ffmpeg with Homebrew:  brew install ffmpeg"
            return
        }

        for (index, clip) in clips.enumerated() {
            // A cancel or a newer run replaces the token; stop quietly.
            guard model.batch.run == token else { return }
            model.report(clip.id, run: token, status: .working(0))

            let outcome = await download(clip, options: request.options, run: token,
                                         ytdlp: ytdlp, ffmpeg: ffmpeg)
            guard model.batch.run == token else { return }

            switch outcome {
            case .saved:
                model.report(clip.id, run: token, status: .saved)
            case .failed(let reason):
                model.report(clip.id, run: token, status: .failed(reason))
                if model.updateAvailable {
                    model.notice = "yt-dlp is outdated, the usual cause. Choose Update below, then retry."
                }
            case .signIn:
                // An IP-level block: every remaining clip would fail the same way.
                finish(from: index, as: .signIn)
                return
            case .failedForAll(let reason):
                finish(from: index, as: .failed(reason))
                return
            }
        }
    }

    private func buildFormat(_ options: ExportOptions) -> String {
        if options.quality == Self.audioOnly { return "bestaudio[acodec^=mp4a]/bestaudio/best" }
        let cap = Self.heights[options.quality].map { "[height<=\($0)]" } ?? ""
        var chains: [String] = []
        if options.preferH264 {
            // YouTube ships avc1 + mp4a next to its AV1/Opus streams; picking
            // those turns the conversion into a remux instead of a re-encode.
            chains.append("bestvideo[vcodec^=avc1]\(cap)+bestaudio[acodec^=mp4a]")
            chains.append("best[vcodec^=avc1][acodec^=mp4a]\(cap)")
        }
        chains.append("bestvideo\(cap)+bestaudio")
        chains.append("best\(cap)")
        chains.append("best")
        return chains.joined(separator: "/")
    }

    private func download(_ clip: Clip, options: ExportOptions, run token: UUID,
                          ytdlp: URL, ffmpeg: URL) async -> Outcome {
        let isAudio = options.quality == Self.audioOnly
        let browser = options.cookies

        var args = [
            "--no-playlist", "--newline", "--no-warnings", "--progress", "--color", "never",
            "--retries", "5", "--fragment-retries", "5", "--extractor-retries", "3",
            "--progress-template",
            "download:PROG|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|"
                + "%(progress.total_bytes_estimate)s",
            "--print", "before_dl:TITLE|%(title)s",
            "--print", "after_move:FILE|%(filepath)s",
            "-f", buildFormat(options),
            "-o", options.folder.appendingPathComponent("%(title)s.%(ext)s").path,
            "--ffmpeg-location", ffmpeg.deletingLastPathComponent().path,
        ]
        args += isAudio
            ? ["-x", "--audio-format", "mp3", "--audio-quality", "192K"]
            : ["--merge-output-format", "mp4"]
        if let runtime = Tools.jsRuntimeArguments { args += runtime }
        if browser != "Off" { args += ["--cookies-from-browser", browser.lowercased()] }
        args.append(clip.url.absoluteString)

        // Video and audio arrive as two streams, one after the other; show them
        // as one bar, with the (much larger) video stream taking the first 90%.
        let progress = StreamProgress()
        let id = clip.id
        let model = model

        let runner = ProcessRunner()
        self.runner = runner
        let result: ProcessRunner.Result
        do {
            result = try await runner.run(ytdlp, args) { line in
                if line.hasPrefix("TITLE|") {
                    let title = String(line.dropFirst(6))
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            model.report(id, run: token, status: .working(progress.value), title: title)
                        }
                    }
                } else if line.hasPrefix("PROG|"), let value = progress.update(line, twoStreams: !isAudio) {
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            model.report(id, run: token, status: .working(value))
                        }
                    }
                }
            }
        } catch {
            return .failed("Couldn't start yt-dlp")
        }

        if result.status != 0 {
            let message = result.stderr
            if Self.needsSignIn(message) {
                return browser == "Off"
                    ? .signIn
                    : .failedForAll("YouTube still wants a sign-in — sign in on \(browser)")
            }
            if browser != "Off", message.lowercased().contains("cookie") {
                return .failedForAll(browser == "Safari"
                    ? "Safari cookies need Full Disk Access"
                    : "Couldn't read \(browser) cookies")
            }
            return .failed(Self.humanize(message))
        }

        var title = clip.title
        var file: URL?
        for line in result.lines {
            if line.hasPrefix("TITLE|") { title = String(line.dropFirst(6)) }
            if line.hasPrefix("FILE|") { file = URL(fileURLWithPath: String(line.dropFirst(5))) }
        }
        if let file { lastFile = file }

        guard !isAudio, let file, FileManager.default.fileExists(atPath: file.path) else { return .saved }
        return await ensureCompatible(file, clip: clip, title: title, run: token, ffmpeg: ffmpeg)
    }

    /// Turns yt-dlp's per-stream progress lines into one 0…1 value.
    private final class StreamProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var stage = 0
        private var lastDownloaded = 0.0
        private var current = 0.0

        var value: Double {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func update(_ line: String, twoStreams: Bool) -> Double? {
            let parts = line.split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count >= 4, let downloaded = Double(parts[1]),
                  let total = Double(parts[2]) ?? Double(parts[3]), total > 0 else { return nil }
            lock.lock()
            defer { lock.unlock() }
            if downloaded < lastDownloaded { stage += 1 }  // the next stream started
            lastDownloaded = downloaded
            let fraction = min(downloaded / total, 1)
            if !twoStreams {
                current = fraction
            } else if stage == 0 {
                current = fraction * 0.9
            } else {
                current = 0.9 + fraction * 0.1
            }
            return current
        }
    }

    // MARK: Premiere compatibility

    private struct Probe: Decodable {
        struct Stream: Decodable {
            let codec_type: String?
            let codec_name: String?
        }
        struct Format: Decodable { let duration: String? }
        let streams: [Stream]?
        let format: Format?
    }

    /// Premiere wants H.264 + AAC; anything else is converted in place.
    private func ensureCompatible(_ file: URL, clip: Clip, title: String, run token: UUID,
                                  ffmpeg: URL) async -> Outcome {
        guard let ffprobe = Tools.find("ffprobe") else { return .saved }

        let probeRunner = ProcessRunner()
        runner = probeRunner
        guard let probed = try? await probeRunner.run(ffprobe, [
            "-v", "error", "-show_entries", "stream=codec_type,codec_name",
            "-show_entries", "format=duration", "-of", "json", file.path,
        ]), probed.status == 0,
            let probe = try? JSONDecoder().decode(
                Probe.self, from: Data(probed.lines.joined(separator: "\n").utf8))
        else { return .saved }

        let video = probe.streams?.first { $0.codec_type == "video" }?.codec_name
        let audio = probe.streams?.first { $0.codec_type == "audio" }?.codec_name
        let videoOK = video == nil || video == "h264"
        let audioOK = audio == nil || audio == "aac"
        if videoOK && audioOK { return .saved }
        guard model.batch.run == token else { return .failed("Cancelled") }

        let duration = probe.format?.duration.flatMap(Double.init) ?? 0
        let what = [videoOK ? nil : "video", audioOK ? nil : "audio"].compactMap { $0 }
            .joined(separator: " and ")
        model.notice = "Converting \(what) of “\(title)” for Premiere…"
        model.report(clip.id, run: token, status: .working(0))

        let output = file.deletingPathExtension().appendingPathExtension("compat.mp4")
        var args = ["-y", "-i", file.path]
        args += videoOK
            ? ["-c:v", "copy"]
            : ["-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p"]
        args += ["-c:a", "aac", "-b:a", "192k", "-movflags", "+faststart",
                 "-nostats", "-progress", "pipe:1", output.path]

        let id = clip.id
        let model = model
        let convertRunner = ProcessRunner()
        runner = convertRunner
        let result = try? await convertRunner.run(ffmpeg, args) { line in
            guard duration > 0, line.hasPrefix("out_time_us="),
                  let micros = Double(line.dropFirst("out_time_us=".count)) else { return }
            let fraction = min(max(micros / 1_000_000 / duration, 0), 1)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { model.report(id, run: token, status: .working(fraction)) }
            }
        }

        let fm = FileManager.default
        let cancelled = model.batch.run != token
        if !cancelled { model.notice = nil }
        let size = (try? fm.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
        guard !cancelled, let result, result.status == 0, size > 0 else {
            try? fm.removeItem(at: output)
            return .failed(cancelled ? "Cancelled" : "Conversion for Premiere failed")
        }
        do {
            try fm.removeItem(at: file)
            try fm.moveItem(at: output, to: file)
        } catch {
            return .failed("Couldn't replace the file after conversion")
        }
        return .saved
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
              let result = try? await ProcessRunner().run(ytdlp, ["--version"]),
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

        let unzip = try await ProcessRunner().run(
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

    // MARK: Error wording

    private static func needsSignIn(_ message: String) -> Bool {
        let low = message.lowercased().replacingOccurrences(of: "’", with: "'")
        return low.contains("sign in to confirm") || low.contains("not a bot")
            || low.contains("--cookies-from-browser")
    }

    /// One short line; the panel shows the full text on hover.
    private static func humanize(_ message: String) -> String {
        let low = message.lowercased()
        if low.contains("private video") { return "Private video" }
        if low.contains("unavailable") || low.contains("not available") { return "Video unavailable" }
        if low.contains("http error 429") || low.contains("too many requests") {
            return "Too many requests — try again later"
        }
        if low.contains("http error 403") || low.contains("forbidden") {
            return "YouTube refused the download — update yt-dlp"
        }
        if low.contains("getaddrinfo") || low.contains("failed to resolve")
            || low.contains("timed out") || low.contains("urlopen") || low.contains("connection") {
            return "Connection problem"
        }
        let lines = message.split(separator: "\n")
        let errorLine = lines.last { $0.contains("ERROR:") } ?? lines.last ?? ""
        var clean = errorLine.replacingOccurrences(of: "ERROR:", with: "")
            .trimmingCharacters(in: .whitespaces)
        // Drop yt-dlp's "[youtube] <id>: " prefix.
        if clean.hasPrefix("["), let colon = clean.range(of: ": ") {
            clean = String(clean[colon.upperBound...])
        }
        if clean.count > 90 { clean = String(clean.prefix(90)) + "…" }
        return clean.isEmpty ? "Download failed" : clean
    }
}
