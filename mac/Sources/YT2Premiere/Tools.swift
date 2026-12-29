import Foundation

/// Locates the command-line tools the app drives (yt-dlp, ffmpeg, ffprobe, a JS runtime).
enum Tools {
    static let appSupport: URL = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("YT2Premiere", isDirectory: true)

    /// Where the app keeps the copy of yt-dlp it downloads and updates itself.
    static var managedBin: URL { appSupport.appendingPathComponent("bin", isDirectory: true) }

    /// Apps started from Finder don't inherit the shell's PATH, so the usual
    /// install locations are searched explicitly.
    static let searchDirs: [String] = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        NSHomeDirectory() + "/.deno/bin",
        NSHomeDirectory() + "/.local/bin",
        "/usr/bin",
    ]

    /// The unpacked official yt-dlp build. Unlike the single-file build, which
    /// unpacks itself on every launch (~12 s), this one starts instantly.
    static var managedYtDlpDir: URL { managedBin.appendingPathComponent("yt-dlp-dist", isDirectory: true) }

    static func find(_ name: String) -> URL? {
        var candidates: [URL] = []
        if let resources = Bundle.main.resourceURL {
            candidates.append(resources.appendingPathComponent(name))
        }
        if name == "yt-dlp" {
            candidates.append(managedYtDlpDir.appendingPathComponent("yt-dlp_macos"))
        }
        candidates.append(managedBin.appendingPathComponent(name))
        candidates += searchDirs.map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }

    /// Environment for child processes: yt-dlp looks up ffmpeg and deno on PATH.
    static var childEnvironment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        let inherited = env["PATH"].map { [$0] } ?? []
        // Binaries embedded in a packaged app come first, as in find(_:).
        let bundled = Bundle.main.resourceURL.map { [$0.path] } ?? []
        env["PATH"] = (bundled + [managedBin.path] + searchDirs + inherited).joined(separator: ":")
        return env
    }

    /// yt-dlp uses deno on its own; any other runtime has to be named.
    static var jsRuntimeArguments: [String]? {
        if find("deno") != nil { return [] }
        for name in ["node", "bun"] where find(name) != nil {
            return ["--js-runtimes", name]
        }
        return nil
    }
}
