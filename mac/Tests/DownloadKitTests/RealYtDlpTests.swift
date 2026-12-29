import XCTest
@testable import DownloadKit

/// The real yt-dlp against a file server on 127.0.0.1 that serves a locally
/// generated VP9/Opus DASH stream: no internet, no cookies. Opt in with
///
///     YT2P_TEST_YTDLP=/path/to/yt-dlp swift test --filter RealYtDlpTests
final class RealYtDlpTests: XCTestCase {
    private var server: Process?

    override func tearDown() {
        server?.terminate()
        super.tearDown()
    }

    private struct Rig {
        let tools: Toolchain
        let folder: URL
        let url: URL
    }

    private func makeRig() async throws -> Rig {
        guard let path = ProcessInfo.processInfo.environment["YT2P_TEST_YTDLP"] else {
            throw XCTSkip("set YT2P_TEST_YTDLP to run against the real yt-dlp")
        }
        guard let ffmpeg = findTool("ffmpeg"), let ffprobe = findTool("ffprobe"),
              let python = findTool("python3") else {
            throw XCTSkip("ffmpeg, ffprobe and python3 are needed")
        }
        let base = try makeScratch(self)
        let site = base.appendingPathComponent("site", isDirectory: true)
        let folder = base.appendingPathComponent("Downloads", isDirectory: true)
        for directory in [site, folder] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        // Separate video and audio streams, like YouTube: yt-dlp has to merge them.
        let encode = Process()
        encode.executableURL = ffmpeg
        encode.arguments = ["-v", "error", "-y",
                            "-f", "lavfi", "-i", "testsrc=duration=6:size=320x240:rate=15",
                            "-f", "lavfi", "-i", "sine=frequency=440:duration=6",
                            "-c:v", "libvpx-vp9", "-deadline", "realtime", "-cpu-used", "8", "-b:v", "400k",
                            "-c:a", "libopus", "-f", "dash", "-dash_segment_type", "webm",
                            site.appendingPathComponent("show.mpd").path]
        try encode.run()
        encode.waitUntilExit()
        XCTAssertEqual(encode.terminationStatus, 0)

        let port = 49000 + Int.random(in: 0..<900)
        let server = Process()
        server.executableURL = python
        server.arguments = ["-m", "http.server", String(port), "--bind", "127.0.0.1", "--directory", site.path]
        server.standardOutput = FileHandle.nullDevice
        server.standardError = FileHandle.nullDevice
        try server.run()
        self.server = server
        let url = URL(string: "http://127.0.0.1:\(port)/show.mpd")!
        let up = await eventually {
            (try? Data(contentsOf: url)) != nil
        }
        XCTAssertTrue(up, "the local file server did not start")

        let tools = Toolchain(ytdlp: URL(fileURLWithPath: path), ffmpeg: ffmpeg, ffprobe: ffprobe)
        return Rig(tools: tools, folder: folder, url: url)
    }

    private func files(_ folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    func testDownloadMergeConvertAndAlreadyDownloaded() async throws {
        let rig = try await makeRig()
        let job = Downloader.Job(id: "show", url: rig.url, title: "?", quality: "1080p Full HD", folder: rig.folder)
        let downloader = Downloader(tools: rig.tools)
        let events = Events()

        let outcome = await downloader.download(job, scope: RunScope()) { events.add($0) }
        guard case .saved(let file) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(file.lastPathComponent, "show.mp4")
        XCTAssertEqual(files(rig.folder), ["show.mp4"])
        XCTAssertEqual(events.titles, ["show"])
        XCTAssertEqual(events.conversions, ["video and audio"])
        XCTAssertFalse(events.progress.isEmpty)

        let probe = try await ProcessRunner().run(rig.tools.ffprobe, [
            "-v", "error", "-show_entries", "stream=codec_name", "-of", "csv=p=0", file.path])
        XCTAssertEqual(probe.lines, ["h264", "aac"])

        // yt-dlp's own "already downloaded" path: put the file back under the
        // name yt-dlp gave it and drop the app's mark.
        let original = rig.folder.appendingPathComponent("show [show].mp4")
        try FileManager.default.moveItem(at: file, to: original)
        removexattr(original.path, OutputNaming.attribute, 0)
        let again = await downloader.download(job, scope: RunScope())
        guard case .saved(let second) = again else { return XCTFail("\(again)") }
        XCTAssertEqual(second.lastPathComponent, "show.mp4")
        XCTAssertEqual(files(rig.folder), ["show.mp4"])

        // And the app's own shortcut: found by its mark, yt-dlp not needed.
        var offline = rig.tools
        offline.ytdlp = URL(fileURLWithPath: "/nonexistent/yt-dlp")
        let third = await Downloader(tools: offline).download(job, scope: RunScope())
        guard case .saved(let found) = third else { return XCTFail("\(third)") }
        XCTAssertEqual(found.lastPathComponent, "show.mp4")
    }

    func testCancelLeavesNoProcessBehind() async throws {
        let rig = try await makeRig()
        var tools = rig.tools
        tools.extraArguments = ["--limit-rate", "4K"]  // slow enough to cancel midway
        let job = Downloader.Job(id: "show", url: rig.url, title: "?", quality: "1080p Full HD", folder: rig.folder)
        let scope = RunScope()
        let events = Events()
        let downloader = Downloader(tools: tools)
        let task = Task { await downloader.download(job, scope: scope) { events.add($0) } }

        let started = await eventually(timeout: 30) { !events.progress.isEmpty }
        XCTAssertTrue(started)
        let before = try await processes(mentioning: rig.folder)
        XCTAssertFalse(before.isEmpty, "expected yt-dlp to be running")

        scope.cancel()
        let outcome = await task.value
        XCTAssertEqual(outcome, .cancelled)
        let after = try await processes(mentioning: rig.folder)
        XCTAssertEqual(after, [], "processes survived the cancel")
    }

    /// Cancelled while ffmpeg writes the MP3: the retry must deliver all of it.
    func testCancelDuringAudioExtractionThenRetry() async throws {
        let rig = try await makeRig()
        let site = rig.folder.deletingLastPathComponent().appendingPathComponent("site")
        let encode = try await ProcessRunner().run(rig.tools.ffmpeg, [
            "-v", "error", "-f", "lavfi", "-i", "sine=duration=3600", "-c:a", "aac", "-b:a", "64k",
            site.appendingPathComponent("tone.m4a").path])
        XCTAssertEqual(encode.status, 0)
        let job = Downloader.Job(id: "tone", url: rig.url.deletingLastPathComponent().appendingPathComponent("tone.m4a"),
                                 title: "?", quality: Quality.audioOnly, folder: rig.folder)
        let downloader = Downloader(tools: rig.tools)
        let scope = RunScope()
        let task = Task { await downloader.download(job, scope: scope) }
        let partial = rig.folder.appendingPathComponent("tone [tone].audio.mp3")
        let extracting = await eventually(timeout: 60) {
            ((try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? Int) ?? 0) > 0
        }
        XCTAssertTrue(extracting)
        scope.cancel()
        let cancelled = await task.value
        XCTAssertEqual(cancelled, .cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: partial.path))

        let retry = await downloader.download(job, scope: RunScope())
        guard case .saved(let file) = retry else { return XCTFail("\(retry)") }
        XCTAssertEqual(files(rig.folder), ["tone.mp3"])
        let probe = try await ProcessRunner().run(rig.tools.ffprobe, [
            "-v", "error", "-show_entries", "format=duration", "-of", "csv=p=0", file.path])
        XCTAssertEqual(Double(probe.lines.first ?? "") ?? 0, 3600, accuracy: 2)
    }

    /// The ids of processes whose command line names `folder`.
    private func processes(mentioning folder: URL) async throws -> [String] {
        let result = try await ProcessRunner().run(URL(fileURLWithPath: "/usr/bin/pgrep"), ["-f", folder.path])
        return result.lines
    }
}
