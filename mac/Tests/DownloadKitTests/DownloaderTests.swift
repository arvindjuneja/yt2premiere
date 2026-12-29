import XCTest
@testable import DownloadKit

/// Drives the real download code with a stand-in for yt-dlp (a script that
/// "downloads" a locally generated clip) and the real ffmpeg and ffprobe.
/// Nothing here touches the network.
final class DownloaderTests: XCTestCase {
    private static var clips: URL!
    private static var ffmpeg: URL?
    private static var ffprobe: URL?

    /// Short test clips: VP9/Opus as YouTube serves above 1080p, and friends.
    override class func setUp() {
        super.setUp()
        ffmpeg = findTool("ffmpeg")
        ffprobe = findTool("ffprobe")
        clips = FileManager.default.temporaryDirectory
            .appendingPathComponent("yt2p-clips-" + UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: clips, withIntermediateDirectories: true)
        guard let ffmpeg else { return }

        func make(_ name: String, size: String = "160x120", _ codecs: [String]) {
            let process = Process()
            process.executableURL = ffmpeg
            process.arguments = ["-v", "error", "-y",
                                 "-f", "lavfi", "-i", "testsrc=duration=1:size=\(size):rate=10",
                                 "-f", "lavfi", "-i", "sine=frequency=440:duration=1"]
                + codecs + [clips.appendingPathComponent(name).path]
            process.standardInput = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
        let vp9 = ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8"]
        make("vp9-opus.mp4", vp9 + ["-c:a", "libopus", "-strict", "-2"])
        make("vp9-opus.webm", vp9 + ["-c:a", "libopus"])
        make("vp9-odd.mp4", size: "161x121", vp9 + ["-c:a", "libopus", "-strict", "-2"])
        make("h264-opus.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "libopus", "-strict", "-2"])
        make("h264-aac.mp4", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        make("h264-aac.mkv", ["-c:v", "libx264", "-pix_fmt", "yuv420p", "-c:a", "aac"])
        make("broken.mp4", ["-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-an"])
    }

    override class func tearDown() {
        try? FileManager.default.removeItem(at: clips)
        super.tearDown()
    }

    /// Stands in for yt-dlp: reads -o and the URL like the real one, copies
    /// $FAKE_CLIP to the output name and prints the lines the app parses.
    /// Like yt-dlp, it skips the download when the output file exists.
    private static let fakeYtDlp = #"""
    while [ $# -gt 0 ]; do
        case "$1" in
            -o) template="$2"; shift ;;
            http*) url="$1" ;;
        esac
        shift
    done
    echo "$url" >> "$FAKE_LOG"
    id="${url##*v=}"
    title="${FAKE_TITLE:-Video $id}"
    case "$FAKE_MODE" in
        signin) echo "ERROR: [youtube] $id: Sign in to confirm you’re not a bot. Use --cookies-from-browser" >&2; exit 1 ;;
        fail) echo "ERROR: [youtube] $id: Private video. Sign in if you've been granted access" >&2; exit 1 ;;
        nofile) echo "TITLE|$title"; exit 0 ;;
    esac
    ext="${FAKE_CLIP##*.}"
    out="${template//%(title).180B/$title}"
    out="${out//%(id)s/$id}"
    out="${out//%(ext)s/$ext}"
    echo "TITLE|$title"
    if [ "$FAKE_MODE" = hang ]; then
        echo "PROG|10|100|NA"
        touch "${out%.*}.temp.mp4"
        sleep 300 &
        echo $! > "$FAKE_LOG.child"
        wait
    fi
    if [ ! -e "$out" ]; then
        echo "PROG|50|100|NA"
        echo "PROG|100|100|NA"
        echo "PROG|5|10|NA"
        cp "$FAKE_CLIP" "$out"
    fi
    echo "ID|$id"
    echo "FILE|$out"
    """#

    private struct Rig {
        let folder: URL
        let log: URL
        let script: URL
        let ffmpeg: URL
        let ffprobe: URL

        func downloader(clip: String, title: String? = nil, mode: String? = nil) -> Downloader {
            var environment = ProcessInfo.processInfo.environment
            environment["FAKE_CLIP"] = DownloaderTests.clips.appendingPathComponent(clip).path
            environment["FAKE_LOG"] = log.path
            environment["FAKE_TITLE"] = title
            environment["FAKE_MODE"] = mode
            return Downloader(tools: Toolchain(ytdlp: script, ffmpeg: ffmpeg, ffprobe: ffprobe,
                                               environment: environment))
        }

        func job(_ id: String, quality: String = "1080p Full HD") -> Downloader.Job {
            Downloader.Job(id: id, url: URL(string: "https://www.youtube.com/watch?v=\(id)")!,
                           title: "youtu.be/\(id)", quality: quality, folder: folder)
        }

        var runs: Int {
            ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").count
        }

        var files: [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
        }

        func codecs(_ file: URL) throws -> [String] {
            let process = Process()
            let pipe = Pipe()
            process.executableURL = ffprobe
            process.arguments = ["-v", "error", "-show_entries", "stream=codec_name,width,height,pix_fmt",
                                 "-of", "csv=p=0", file.path]
            process.standardOutput = pipe
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
        }
    }

    private func makeRig() throws -> Rig {
        guard let ffmpeg = Self.ffmpeg, let ffprobe = Self.ffprobe else {
            throw XCTSkip("ffmpeg and ffprobe are needed for this test")
        }
        guard FileManager.default.fileExists(atPath: Self.clips.appendingPathComponent("vp9-opus.mp4").path) else {
            throw XCTSkip("this ffmpeg cannot encode VP9/Opus test clips")
        }
        let base = try makeScratch(self)
        let folder = base.appendingPathComponent("Downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let script = try writeScript(Self.fakeYtDlp, to: base.appendingPathComponent("yt-dlp"))
        return Rig(folder: folder, log: base.appendingPathComponent("log"), script: script,
                   ffmpeg: ffmpeg, ffprobe: ffprobe)
    }

    private func saved(_ outcome: Downloader.Outcome, file: StaticString = #filePath, line: UInt = #line) throws -> URL {
        guard case .saved(let url) = outcome else {
            XCTFail("expected saved, got \(outcome)", file: file, line: line)
            throw XCTSkip("not saved")
        }
        return url
    }

    // MARK: Conversion

    func testVP9OpusIsConvertedToH264AAC() async throws {
        let rig = try makeRig()
        let events = Events()
        let outcome = await rig.downloader(clip: "vp9-opus.mp4", title: "My Clip")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope()) { events.add($0) }
        let file = try saved(outcome)

        XCTAssertEqual(file.lastPathComponent, "My Clip.mp4")
        XCTAssertEqual(rig.files, ["My Clip.mp4"], "no leftovers next to the result")
        let codecs = try rig.codecs(file)
        XCTAssertEqual(codecs.count, 2)
        XCTAssertTrue(codecs[0].hasPrefix("h264,160,120,yuv420p"), codecs[0])
        XCTAssertTrue(codecs[1].hasPrefix("aac"), codecs[1])

        XCTAssertEqual(events.titles, ["My Clip"])
        XCTAssertEqual(events.conversions, ["video and audio"])
        XCTAssertTrue(events.finishedConverting)
        // The two streams share one bar; conversion then reports its own progress.
        XCTAssertEqual(events.progress.prefix(3).map { ($0 * 100).rounded() }, [45, 90, 95])
        XCTAssertGreaterThan(events.progress.count, 3, "no progress from the conversion")
    }

    func testOnlyTheWrongStreamIsReEncoded() async throws {
        let rig = try makeRig()
        let events = Events()
        let outcome = await rig.downloader(clip: "h264-opus.mp4")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope()) { events.add($0) }
        let file = try saved(outcome)
        XCTAssertEqual(events.conversions, ["audio"])
        let codecs = try rig.codecs(file)
        XCTAssertTrue(codecs[0].hasPrefix("h264"))
        XCTAssertTrue(codecs[1].hasPrefix("aac"))

        let both = Downloader.conversionArguments(input: file, output: file, videoOK: true, audioOK: false)
        XCTAssertTrue(both.contains("copy") && both.contains("aac") && !both.contains("libx264"))
        let video = Downloader.conversionArguments(input: file, output: file, videoOK: false, audioOK: true)
        XCTAssertEqual(video.filter { $0 == "copy" }.count, 1)
        XCTAssertTrue(video.contains("libx264") && !video.contains("aac"))
    }

    func testCompatibleFileIsLeftAlone() async throws {
        let rig = try makeRig()
        let events = Events()
        let source = Self.clips.appendingPathComponent("h264-aac.mp4")
        let outcome = await rig.downloader(clip: "h264-aac.mp4", title: "Fine")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope()) { events.add($0) }
        let file = try saved(outcome)
        XCTAssertEqual(file.lastPathComponent, "Fine.mp4")
        XCTAssertTrue(events.conversions.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: source))
    }

    func testOddDimensionsStillConvert() async throws {
        let rig = try makeRig()
        let outcome = await rig.downloader(clip: "vp9-odd.mp4").download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        let codecs = try rig.codecs(try saved(outcome))
        XCTAssertTrue(codecs[0].hasPrefix("h264,162,122,yuv420p"), codecs[0])
    }

    /// A download that was not merged keeps the site's container.
    func testOtherContainersBecomeMP4() async throws {
        let rig = try makeRig()
        let webm = await rig.downloader(clip: "vp9-opus.webm", title: "Web")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(try saved(webm).lastPathComponent, "Web.mp4")
        XCTAssertTrue(try rig.codecs(try saved(webm))[0].hasPrefix("h264"))

        let events = Events()
        let mkv = await rig.downloader(clip: "h264-aac.mkv", title: "Matroska")
            .download(rig.job("bbbbbbbbbbb"), scope: RunScope()) { events.add($0) }
        XCTAssertEqual(try saved(mkv).lastPathComponent, "Matroska.mp4")
        XCTAssertTrue(events.conversions.isEmpty, "a remux is not announced as a conversion")
        XCTAssertEqual(rig.files, ["Matroska.mp4", "Web.mp4"])
    }

    func testFailedConversionKeepsTheDownloadAndReports() async throws {
        let rig = try makeRig()
        // A "ffmpeg" that always fails.
        let broken = try writeScript("echo boom >&2; exit 1", to: rig.script.deletingLastPathComponent()
            .appendingPathComponent("ffmpeg"))
        var tools = rig.downloader(clip: "vp9-opus.mp4", title: "Clip").tools
        tools.ffmpeg = broken
        let outcome = await Downloader(tools: tools).download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(outcome, .failed("Conversion for Premiere failed"))
        XCTAssertEqual(rig.files, ["Clip [aaaaaaaaaaa].mp4"])

        // The retry picks the download up again and finishes the job.
        let retry = await rig.downloader(clip: "vp9-opus.mp4", title: "Clip")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(try saved(retry).lastPathComponent, "Clip.mp4")
        XCTAssertTrue(try rig.codecs(try saved(retry))[0].hasPrefix("h264"))
    }

    // MARK: File names

    func testSameTitleDifferentVideos() async throws {
        let rig = try makeRig()
        let first = await rig.downloader(clip: "h264-aac.mp4", title: "Same Title")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        let second = await rig.downloader(clip: "vp9-opus.mp4", title: "Same Title")
            .download(rig.job("bbbbbbbbbbb"), scope: RunScope())

        let a = try saved(first), b = try saved(second)
        XCTAssertEqual(a.lastPathComponent, "Same Title.mp4")
        XCTAssertEqual(b.lastPathComponent, "Same Title [bbbbbbbbbbb].mp4")
        XCTAssertEqual(rig.files, ["Same Title [bbbbbbbbbbb].mp4", "Same Title.mp4"])
        // Each file is its own video: the first was not touched by the second.
        XCTAssertEqual(try Data(contentsOf: a), try Data(contentsOf: Self.clips.appendingPathComponent("h264-aac.mp4")))
        XCTAssertNotEqual(try Data(contentsOf: a), try Data(contentsOf: b))
        XCTAssertEqual(rig.runs, 2)

        // Asking for either again finds the right file without downloading.
        let again = await rig.downloader(clip: "broken.mp4", title: "Same Title")
            .download(rig.job("bbbbbbbbbbb"), scope: RunScope())
        XCTAssertEqual(try saved(again).lastPathComponent, b.lastPathComponent)
        let againFirst = await rig.downloader(clip: "broken.mp4", title: "Same Title")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(try saved(againFirst).lastPathComponent, a.lastPathComponent)
        XCTAssertEqual(rig.runs, 2)
    }

    /// A file with the plain name that the app did not make is never replaced.
    func testForeignFileWithTheSameNameIsKept() async throws {
        let rig = try makeRig()
        let foreign = rig.folder.appendingPathComponent("Holiday.mp4")
        try "someone else's file".write(to: foreign, atomically: true, encoding: .utf8)

        let outcome = await rig.downloader(clip: "h264-aac.mp4", title: "Holiday")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(try saved(outcome).lastPathComponent, "Holiday [aaaaaaaaaaa].mp4")
        XCTAssertEqual(try String(contentsOf: foreign, encoding: .utf8), "someone else's file")
    }

    func testAudioAndVideoOfOneVideoCoexist() async throws {
        let rig = try makeRig()
        let video = await rig.downloader(clip: "h264-aac.mp4", title: "Song")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        // The stand-in "extracts" a file named .mp3; its content is irrelevant here.
        let mp3 = Self.clips.appendingPathComponent("tone.mp3")
        try Data("mp3".utf8).write(to: mp3)
        let audio = await rig.downloader(clip: "tone.mp3", title: "Song")
            .download(rig.job("aaaaaaaaaaa", quality: Quality.audioOnly), scope: RunScope())
        XCTAssertEqual(try saved(video).lastPathComponent, "Song.mp4")
        XCTAssertEqual(try saved(audio).lastPathComponent, "Song.mp3")
        XCTAssertEqual(rig.runs, 2)
    }

    /// yt-dlp takes an MP3 that was cut off for a finished one. It must be
    /// gone after a cancel, and before a run that follows a crash.
    func testInterruptedAudioIsNotReused() async throws {
        let rig = try makeRig()
        let mp3 = Self.clips.appendingPathComponent("whole.mp3")
        try Data("whole".utf8).write(to: mp3)
        let cutOff = rig.folder.appendingPathComponent("Song [aaaaaaaaaaa].audio.mp3")
        try Data("cut".utf8).write(to: cutOff)

        let outcome = await rig.downloader(clip: "whole.mp3", title: "Song")
            .download(rig.job("aaaaaaaaaaa", quality: Quality.audioOnly), scope: RunScope())
        XCTAssertEqual(try saved(outcome).lastPathComponent, "Song.mp3")
        XCTAssertEqual(try String(contentsOf: try saved(outcome), encoding: .utf8), "whole")
        XCTAssertEqual(rig.files, ["Song.mp3"])
    }

    /// An unchecked file is not "saved"; the retry checks it again.
    func testFailedCheckIsReported() async throws {
        let rig = try makeRig()
        var tools = rig.downloader(clip: "vp9-opus.mp4", title: "Clip").tools
        tools.ffprobe = try writeScript("exit 1", to: rig.script.deletingLastPathComponent()
            .appendingPathComponent("ffprobe"))
        let outcome = await Downloader(tools: tools).download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(outcome, .failed("Couldn't check the file for Premiere"))
        let retry = await rig.downloader(clip: "vp9-opus.mp4", title: "Clip")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertTrue(try rig.codecs(try saved(retry))[0].hasPrefix("h264"))
    }

    /// yt-dlp's own "already downloaded" path: the file with the ID in its
    /// name is there, nothing is fetched, the FILE line still arrives.
    func testAlreadyDownloadedByYtDlp() async throws {
        let rig = try makeRig()
        let leftover = rig.folder.appendingPathComponent("Clip [aaaaaaaaaaa].mp4")
        try FileManager.default.copyItem(at: Self.clips.appendingPathComponent("h264-aac.mp4"), to: leftover)

        let events = Events()
        let outcome = await rig.downloader(clip: "broken.mp4", title: "Clip")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope()) { events.add($0) }
        let file = try saved(outcome)
        XCTAssertEqual(file.lastPathComponent, "Clip.mp4")
        XCTAssertEqual(OutputNaming.tag(of: file), "aaaaaaaaaaa")
        XCTAssertTrue(events.progress.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: Self.clips.appendingPathComponent("h264-aac.mp4")))
    }

    func testNoFileIsNotReportedAsSaved() async throws {
        let rig = try makeRig()
        let outcome = await rig.downloader(clip: "h264-aac.mp4", mode: "nofile")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(outcome, .failed("yt-dlp finished without a file"))
    }

    // MARK: Errors and cancelling

    func testSignInAndFailures() async throws {
        let rig = try makeRig()
        let signIn = await rig.downloader(clip: "h264-aac.mp4", mode: "signin")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(signIn, .signIn)

        var withBrowser = rig.job("aaaaaaaaaaa")
        withBrowser.browser = "Firefox"
        let still = await rig.downloader(clip: "h264-aac.mp4", mode: "signin").download(withBrowser, scope: RunScope())
        XCTAssertEqual(still, .failedForAll("YouTube still wants a sign-in — sign in on Firefox"))

        let failed = await rig.downloader(clip: "h264-aac.mp4", mode: "fail")
            .download(rig.job("aaaaaaaaaaa"), scope: RunScope())
        XCTAssertEqual(failed, .failed("Private video"))
        XCTAssertTrue(rig.files.isEmpty)
    }

    func testCancelStopsYtDlpAndItsChildren() async throws {
        let rig = try makeRig()
        let scope = RunScope()
        let events = Events()
        let downloader = rig.downloader(clip: "h264-aac.mp4", title: "Long", mode: "hang")
        let job = rig.job("aaaaaaaaaaa")
        let task = Task { await downloader.download(job, scope: scope) { events.add($0) } }

        let childFile = URL(fileURLWithPath: rig.log.path + ".child")
        let started = await eventually { FileManager.default.fileExists(atPath: childFile.path) && !events.progress.isEmpty }
        XCTAssertTrue(started)
        let child = pid_t(try String(contentsOf: childFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines))!
        XCTAssertTrue(isAlive(child))

        scope.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        let gone = await eventually { !isAlive(child) }
        XCTAssertTrue(gone, "yt-dlp's child survived the cancel")
        XCTAssertTrue(rig.files.isEmpty, "the half-merged file was left behind: \(rig.files)")
    }

    func testCancelDuringConversion() async throws {
        let rig = try makeRig()
        // A "ffmpeg" that never finishes.
        let slow = try writeScript(#"for last; do :; done; touch "$last"; sleep 300 & echo $! > "$FAKE_LOG.child"; wait"#,
                                   to: rig.script.deletingLastPathComponent().appendingPathComponent("ffmpeg"))
        var tools = rig.downloader(clip: "vp9-opus.mp4", title: "Clip").tools
        tools.ffmpeg = slow
        let scope = RunScope()
        let downloader = Downloader(tools: tools)
        let job = rig.job("aaaaaaaaaaa")
        let task = Task { await downloader.download(job, scope: scope) }

        let childFile = URL(fileURLWithPath: rig.log.path + ".child")
        let started = await eventually { FileManager.default.fileExists(atPath: childFile.path) }
        XCTAssertTrue(started)
        scope.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(rig.files, ["Clip [aaaaaaaaaaa].mp4"], "the unfinished conversion output was left behind")
    }

    func testCancelledScopeStartsNothing() async throws {
        let rig = try makeRig()
        let scope = RunScope()
        scope.cancel()
        let outcome = await rig.downloader(clip: "h264-aac.mp4").download(rig.job("aaaaaaaaaaa"), scope: scope)
        XCTAssertEqual(outcome, .cancelled)
        XCTAssertEqual(rig.runs, 0)
    }

    // MARK: Arguments

    func testCookieArguments() {
        let downloader = Downloader(tools: Toolchain(
            ytdlp: URL(fileURLWithPath: "/x/yt-dlp"), ffmpeg: URL(fileURLWithPath: "/x/ffmpeg"),
            ffprobe: URL(fileURLWithPath: "/x/ffprobe"), extraArguments: ["--js-runtimes", "node"]))
        let cookies = URL(fileURLWithPath: "/tmp/dummy-cookies.txt")
        var job = Downloader.Job(id: "aaaaaaaaaaa", url: URL(string: "https://www.youtube.com/watch?v=aaaaaaaaaaa")!,
                                 title: "t", quality: "720p HD", folder: URL(fileURLWithPath: "/tmp/out"),
                                 cookieFile: cookies)

        var args = downloader.arguments(for: job)
        XCTAssertEqual(args.last, "https://www.youtube.com/watch?v=aaaaaaaaaaa")
        XCTAssertTrue(args.contains("/tmp/out/%(title).180B [%(id)s].%(ext)s"))
        XCTAssertEqual(args[args.firstIndex(of: "--cookies")! + 1], cookies.path)
        XCTAssertFalse(args.contains("--cookies-from-browser"))
        XCTAssertTrue(args.contains("--js-runtimes"))
        XCTAssertTrue(args.contains("--merge-output-format"))

        // The extension's cookies are used only while "Browser cookies" is Off.
        job.browser = "Firefox"
        args = downloader.arguments(for: job)
        XCTAssertEqual(args[args.firstIndex(of: "--cookies-from-browser")! + 1], "firefox")
        XCTAssertFalse(args.contains("--cookies"))

        job.browser = "Off"
        job.cookieFile = nil
        job.quality = Quality.audioOnly
        args = downloader.arguments(for: job)
        XCTAssertFalse(args.contains("--cookies") || args.contains("--cookies-from-browser"))
        XCTAssertTrue(args.contains("-x") && !args.contains("--merge-output-format"))
    }

    func testFormatSelector() {
        XCTAssertEqual(Quality.format("720p HD", preferH264: true),
                       "bestvideo[vcodec^=avc1][height<=720]+bestaudio[acodec^=mp4a]/"
                           + "best[vcodec^=avc1][acodec^=mp4a][height<=720]/"
                           + "bestvideo[height<=720]+bestaudio/best[height<=720]/best")
        XCTAssertEqual(Quality.format("Best available (up to 4K)", preferH264: false), "bestvideo+bestaudio/best/best")
        XCTAssertEqual(Quality.format(Quality.audioOnly, preferH264: true), "bestaudio[acodec^=mp4a]/bestaudio/best")
    }

    func testDiagnosis() {
        XCTAssertTrue(Diagnosis.needsSignIn("ERROR: [youtube] x: Sign in to confirm you’re not a bot."))
        XCTAssertFalse(Diagnosis.needsSignIn("ERROR: [youtube] x: Video unavailable"))
        XCTAssertEqual(Diagnosis.humanize("WARNING: x\nERROR: [youtube] abc: Something odd happened"), "Something odd happened")
        XCTAssertEqual(Diagnosis.humanize("ERROR: unable to download: HTTP Error 429"), "Too many requests — try again later")
        XCTAssertEqual(Diagnosis.humanize(""), "Download failed")
    }
}

/// Collects a download's events from whatever thread reports them.
final class Events: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [Downloader.Event] = []

    func add(_ event: Downloader.Event) {
        lock.lock()
        events.append(event)
        lock.unlock()
    }

    private var all: [Downloader.Event] {
        lock.lock()
        defer { lock.unlock() }
        return events
    }

    var titles: [String] {
        all.compactMap { if case .title(let title) = $0 { return title }; return nil }
    }
    var progress: [Double] {
        all.compactMap { if case .progress(let value) = $0 { return value }; return nil }
    }
    var conversions: [String] {
        all.compactMap { if case .converting(let what, _) = $0 { return what }; return nil }
    }
    var finishedConverting: Bool {
        all.contains { if case .converted = $0 { return true }; return false }
    }
}
