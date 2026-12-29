import Foundation
import FrostCore
import FrostUI

/// The quality choices and the yt-dlp format selector for each.
public enum Quality {
    public static let audioOnly = "Audio only (MP3)"
    public static let all = [
        "Best available (up to 4K)", "1080p Full HD", "720p HD", "480p SD", audioOnly,
    ]
    private static let heights = ["1080p Full HD": 1080, "720p HD": 720, "480p SD": 480]

    public static func format(_ quality: String, preferH264: Bool) -> String {
        if quality == audioOnly { return "bestaudio[acodec^=mp4a]/bestaudio/best" }
        let cap = heights[quality].map { "[height<=\($0)]" } ?? ""
        var chains: [String] = []
        if preferH264 {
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
}

/// The command-line tools a download needs.
public struct Toolchain: Sendable {
    public var ytdlp: URL
    public var ffmpeg: URL
    public var ffprobe: URL
    /// Environment for the child processes: yt-dlp looks up ffmpeg and deno on PATH.
    public var environment: [String: String]
    /// Extra yt-dlp arguments, e.g. which JavaScript runtime to use.
    public var extraArguments: [String]

    public init(ytdlp: URL, ffmpeg: URL, ffprobe: URL,
                environment: [String: String] = ProcessInfo.processInfo.environment,
                extraArguments: [String] = []) {
        self.ytdlp = ytdlp
        self.ffmpeg = ffmpeg
        self.ffprobe = ffprobe
        self.environment = environment
        self.extraArguments = extraArguments
    }
}

/// Downloads one video with yt-dlp and makes sure Premiere can open it.
public struct Downloader: Sendable {
    public enum Outcome: Equatable, Sendable {
        case saved(URL)
        case signIn
        /// A problem every remaining clip would hit too (e.g. unreadable cookies).
        case failedForAll(String)
        case failed(String)
        case cancelled
    }

    public enum Event: Sendable {
        case title(String)
        case progress(Double)
        /// Re-encoding has started; `what` is "video", "audio" or "video and audio".
        case converting(what: String, title: String)
        case converted
    }

    public struct Job: Sendable {
        public var id: String
        public var url: URL
        public var title: String
        public var quality: String
        public var preferH264: Bool
        /// "Off", or the browser whose cookies yt-dlp should read.
        public var browser: String
        public var folder: URL
        /// A Netscape cookie file, used only when `browser` is "Off".
        public var cookieFile: URL?

        public init(id: String, url: URL, title: String, quality: String, preferH264: Bool = true,
                    browser: String = "Off", folder: URL, cookieFile: URL? = nil) {
            self.id = id
            self.url = url
            self.title = title
            self.quality = quality
            self.preferH264 = preferH264
            self.browser = browser
            self.folder = folder
            self.cookieFile = cookieFile
        }

        public init(_ clip: Clip, options: ExportOptions, cookieFile: URL?) {
            self.init(id: clip.id, url: clip.url, title: clip.title, quality: options.quality,
                      preferH264: options.preferH264, browser: options.cookies,
                      folder: options.folder, cookieFile: cookieFile)
        }
    }

    public let tools: Toolchain

    public init(tools: Toolchain) {
        self.tools = tools
    }

    func arguments(for job: Job) -> [String] {
        let isAudio = job.quality == Quality.audioOnly
        var args = [
            "--no-playlist", "--newline", "--no-warnings", "--progress", "--color", "never",
            "--retries", "5", "--fragment-retries", "5", "--extractor-retries", "3",
            "--progress-template",
            "download:PROG|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|"
                + "%(progress.total_bytes_estimate)s",
            "--print", "before_dl:TITLE|%(title)s",
            "--print", "after_move:ID|%(id)s",
            "--print", "after_move:FILE|%(filepath)s",
            "-f", Quality.format(job.quality, preferH264: job.preferH264),
            "-o", job.folder.appendingPathComponent(
                isAudio ? OutputNaming.audioTemplate : OutputNaming.template).path,
            "--ffmpeg-location", tools.ffmpeg.deletingLastPathComponent().path,
        ]
        args += isAudio
            ? ["-x", "--audio-format", "mp3", "--audio-quality", "192K"]
            : ["--merge-output-format", "mp4"]
        args += tools.extraArguments
        if job.browser != "Off" {
            args += ["--cookies-from-browser", job.browser.lowercased()]
        } else if let cookies = job.cookieFile {
            args += ["--cookies", cookies.path]
        }
        args.append(job.url.absoluteString)
        return args
    }

    public func download(_ job: Job, scope: RunScope,
                         onEvent: @escaping @Sendable (Event) -> Void = { _ in }) async -> Outcome {
        let isAudio = job.quality == Quality.audioOnly

        // Already here from an earlier download, under whatever name it got.
        if let done = OutputNaming.existing(id: job.id, ext: isAudio ? "mp3" : "mp4", in: job.folder) {
            return .saved(done)
        }
        // From a run that was cut short, e.g. by a crash.
        removeLeftovers(of: job)

        // Video and audio arrive as two streams, one after the other; show them
        // as one bar, with the (much larger) video stream taking the first 90%.
        let progress = StreamProgress()
        let result: ProcessRunner.Result
        do {
            result = try await scope.run(tools.ytdlp, arguments(for: job), environment: tools.environment) { line in
                if line.hasPrefix("TITLE|") {
                    onEvent(.title(String(line.dropFirst(6))))
                } else if line.hasPrefix("PROG|"), let value = progress.update(line, twoStreams: !isAudio) {
                    onEvent(.progress(value))
                }
            }
        } catch is ProcessRunner.Cancelled {
            removeLeftovers(of: job)
            return .cancelled
        } catch {
            return .failed("Couldn't start yt-dlp")
        }

        if result.status != 0 {
            let message = result.stderr
            if Diagnosis.needsSignIn(message) {
                return job.browser == "Off"
                    ? .signIn
                    : .failedForAll("YouTube still wants a sign-in — sign in on \(job.browser)")
            }
            if job.browser != "Off", message.lowercased().contains("cookie") {
                return .failedForAll(job.browser == "Safari"
                    ? "Safari cookies need Full Disk Access"
                    : "Couldn't read \(job.browser) cookies")
            }
            return .failed(Diagnosis.humanize(message))
        }

        var title = job.title
        var nameID = job.id
        var path: String?
        for line in result.lines {
            if line.hasPrefix("TITLE|") { title = String(line.dropFirst(6)) }
            if line.hasPrefix("ID|") { nameID = String(line.dropFirst(3)) }
            if line.hasPrefix("FILE|") { path = String(line.dropFirst(5)) }
        }
        guard let path, FileManager.default.fileExists(atPath: path) else {
            return .failed("yt-dlp finished without a file")
        }
        let file = URL(fileURLWithPath: path)

        if isAudio { return .saved(OutputNaming.settle(file, id: nameID, tag: job.id)) }
        switch await ensureCompatible(file, title: title, scope: scope, onEvent: onEvent) {
        case .success(let video): return .saved(OutputNaming.settle(video, id: nameID, tag: job.id))
        case .failure(let problem): return problem.outcome
        }
    }

    /// A cancelled merge leaves "Title [id].temp.mp4" behind, a cancelled audio
    /// extraction a cut-off "Title [id].audio.mp3", which yt-dlp would take for
    /// a finished one. Partial downloads (.part) stay: the next attempt resumes them.
    private func removeLeftovers(of job: Job) {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: job.folder.path)) ?? []
        let stem = " [\(job.id)]"
        for name in names where name.contains(stem + ".temp.")
            || name.contains(stem + OutputNaming.audioMark + ".temp.")
            || name.hasSuffix(stem + OutputNaming.audioMark + ".mp3") {
            try? fm.removeItem(at: job.folder.appendingPathComponent(name))
        }
    }

    /// Turns yt-dlp's per-stream progress lines into one 0…1 value.
    final class StreamProgress: @unchecked Sendable {
        private let lock = NSLock()
        private var stage = 0
        private var lastDownloaded = 0.0
        private var current = 0.0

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

    /// The ffmpeg arguments that turn `input` into H.264 + AAC, copying
    /// whichever stream is fine already.
    static func conversionArguments(input: URL, output: URL, videoOK: Bool, audioOK: Bool) -> [String] {
        var args = ["-y", "-v", "error", "-i", input.path]
        args += videoOK
            ? ["-c:v", "copy"]
            // H.264 in yuv420p needs even dimensions; pad an odd one by a pixel.
            : ["-c:v", "libx264", "-preset", "medium", "-crf", "20", "-pix_fmt", "yuv420p",
               "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2"]
        args += audioOK ? ["-c:a", "copy"] : ["-c:a", "aac", "-b:a", "192k"]
        args += ["-movflags", "+faststart", "-nostats", "-progress", "pipe:1", output.path]
        return args
    }

    private struct Problem: Error {
        let outcome: Outcome
    }

    /// Premiere wants H.264 + AAC in an MP4; anything else is converted.
    /// Returns the file to keep: `file` itself, or its .mp4 replacement.
    private func ensureCompatible(_ file: URL, title: String, scope: RunScope,
                                  onEvent: @escaping @Sendable (Event) -> Void) async -> Result<URL, Problem> {
        let probed: ProcessRunner.Result
        do {
            probed = try await scope.run(tools.ffprobe, [
                "-v", "error", "-show_entries", "stream=codec_type,codec_name",
                "-show_entries", "format=duration", "-of", "json", file.path,
            ], environment: tools.environment)
        } catch is ProcessRunner.Cancelled {
            return .failure(Problem(outcome: .cancelled))
        } catch {
            return .failure(Problem(outcome: .failed("Couldn't start ffprobe")))
        }
        // Not "saved": an unchecked file may not open in Premiere, and once it
        // is marked as finished a retry would never look at it again.
        guard probed.status == 0,
              let probe = try? JSONDecoder().decode(
                Probe.self, from: Data(probed.lines.joined(separator: "\n").utf8))
        else { return .failure(Problem(outcome: .failed("Couldn't check the file for Premiere"))) }

        let video = probe.streams?.first { $0.codec_type == "video" }?.codec_name
        let audio = probe.streams?.first { $0.codec_type == "audio" }?.codec_name
        let videoOK = video == nil || video == "h264"
        let audioOK = audio == nil || audio == "aac"
        // A single-file download keeps the site's container (e.g. .webm).
        let target = file.deletingPathExtension().appendingPathExtension("mp4")
        if videoOK && audioOK && target == file { return .success(file) }

        let duration = probe.format?.duration.flatMap(Double.init) ?? 0
        if !(videoOK && audioOK) {
            let what = [videoOK ? nil : "video", audioOK ? nil : "audio"].compactMap { $0 }
                .joined(separator: " and ")
            onEvent(.converting(what: what, title: title))
        }
        defer { onEvent(.converted) }

        let fm = FileManager.default
        let output = file.deletingPathExtension().appendingPathExtension("compat.mp4")
        let args = Self.conversionArguments(input: file, output: output, videoOK: videoOK, audioOK: audioOK)
        let result: ProcessRunner.Result
        do {
            result = try await scope.run(tools.ffmpeg, args, environment: tools.environment) { line in
                guard duration > 0, line.hasPrefix("out_time_us="),
                      let micros = Double(line.dropFirst("out_time_us=".count)) else { return }
                onEvent(.progress(min(max(micros / 1_000_000 / duration, 0), 1)))
            }
        } catch is ProcessRunner.Cancelled {
            try? fm.removeItem(at: output)
            return .failure(Problem(outcome: .cancelled))
        } catch {
            return .failure(Problem(outcome: .failed("Couldn't start ffmpeg")))
        }

        let size = (try? fm.attributesOfItem(atPath: output.path)[.size] as? Int) ?? 0
        guard result.status == 0, size > 0 else {
            try? fm.removeItem(at: output)
            return .failure(Problem(outcome: .failed("Conversion for Premiere failed")))
        }
        // One step: the download is never missing, not even for a moment.
        guard rename(output.path, target.path) == 0 else {
            try? fm.removeItem(at: output)
            return .failure(Problem(outcome: .failed("Couldn't replace the file after conversion")))
        }
        if target != file { try? fm.removeItem(at: file) }
        return .success(target)
    }
}

/// Reads yt-dlp's error output.
public enum Diagnosis {
    public static func needsSignIn(_ message: String) -> Bool {
        let low = message.lowercased().replacingOccurrences(of: "’", with: "'")
        return low.contains("sign in to confirm") || low.contains("not a bot")
            || low.contains("--cookies-from-browser")
    }

    /// One short line; the panel shows the full text on hover.
    public static func humanize(_ message: String) -> String {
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
