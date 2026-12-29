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
        env["PATH"] = ([managedBin.path] + searchDirs + inherited).joined(separator: ":")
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

/// Runs one child process, streaming stdout line by line.
final class ProcessRunner: @unchecked Sendable {
    struct Result {
        let status: Int32
        let lines: [String]
        let stderr: String
    }

    private let lock = NSLock()
    private var process: Process?

    func cancel() {
        lock.lock()
        let running = process
        lock.unlock()
        if let running, running.isRunning { running.terminate() }
    }

    private func setProcess(_ proc: Process) {
        lock.lock()
        process = proc
        lock.unlock()
    }

    func run(_ executable: URL, _ arguments: [String],
             onLine: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Result {
        let proc = Process()
        proc.executableURL = executable
        proc.arguments = arguments
        proc.environment = Tools.childEnvironment
        proc.standardInput = FileHandle.nullDevice

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let state = StreamState(onLine: onLine)
        outPipe.fileHandleForReading.readabilityHandler = { handle in
            state.appendOut(handle.availableData)
        }
        errPipe.fileHandleForReading.readabilityHandler = { handle in
            state.appendErr(handle.availableData)
        }

        setProcess(proc)

        return try await withCheckedThrowingContinuation { continuation in
            proc.terminationHandler = { finished in
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                state.appendOut(outPipe.fileHandleForReading.readDataToEndOfFile())
                state.appendErr(errPipe.fileHandleForReading.readDataToEndOfFile())
                let (lines, stderr) = state.finish()
                continuation.resume(returning: Result(
                    status: finished.terminationStatus, lines: lines, stderr: stderr))
            }
            do {
                try proc.run()
            } catch {
                proc.terminationHandler = nil
                outPipe.fileHandleForReading.readabilityHandler = nil
                errPipe.fileHandleForReading.readabilityHandler = nil
                continuation.resume(throwing: error)
            }
        }
    }

    /// Buffers pipe output; both pipes and the termination handler call in from
    /// different queues, so everything goes through one lock.
    private final class StreamState: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Data()
        private var lines: [String] = []
        private var errData = Data()
        private let onLine: @Sendable (String) -> Void

        init(onLine: @escaping @Sendable (String) -> Void) { self.onLine = onLine }

        func appendOut(_ data: Data) {
            guard !data.isEmpty else { return }
            lock.lock()
            pending.append(data)
            var ready: [String] = []
            while let newline = pending.firstIndex(where: { $0 == 0x0A || $0 == 0x0D }) {
                let chunk = pending[pending.startIndex..<newline]
                pending.removeSubrange(pending.startIndex...newline)
                if !chunk.isEmpty { ready.append(String(decoding: chunk, as: UTF8.self)) }
            }
            lines += ready
            lock.unlock()
            ready.forEach(onLine)
        }

        func appendErr(_ data: Data) {
            guard !data.isEmpty else { return }
            lock.lock()
            errData.append(data)
            lock.unlock()
        }

        func finish() -> ([String], String) {
            lock.lock()
            var tail: String?
            if !pending.isEmpty {
                tail = String(decoding: pending, as: UTF8.self)
                pending.removeAll()
            }
            if let tail { lines.append(tail) }
            let result = (lines, String(decoding: errData, as: UTF8.self))
            lock.unlock()
            if let tail { onLine(tail) }
            return result
        }
    }
}
