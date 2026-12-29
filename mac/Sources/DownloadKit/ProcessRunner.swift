import Foundation

/// Runs one child process in its own process group, streaming stdout line by
/// line. Cancelling stops the whole group, so helpers the child started
/// (yt-dlp runs ffmpeg) go down with it. A runner is used for one process.
public final class ProcessRunner: @unchecked Sendable {
    public struct Result: Sendable {
        /// The exit code, or 128 + the signal number that ended the process.
        public let status: Int32
        public let lines: [String]
        public let stderr: String
    }

    /// Thrown by `run` when the runner was cancelled, before or after the start.
    public struct Cancelled: Error {
        public init() {}
    }

    /// How long a cancelled group gets to exit before it is killed.
    static let grace: TimeInterval = 2

    private let environment: [String: String]
    private let lock = NSLock()
    private var pid: pid_t?
    private var exited = false
    private var cancelled = false

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.environment = environment
    }

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    /// Stop the process and its children. Safe at any time: before the start
    /// (the process is then never launched), while running, or after the end.
    public func cancel() {
        lock.lock()
        defer { lock.unlock() }
        guard !cancelled else { return }
        cancelled = true
        guard let pid, !exited else { return }
        killpg(pid, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.grace) { [self] in
            lock.lock()
            defer { lock.unlock() }
            // Until `exited` is set the child is not reaped, so the id is still its own.
            if !exited { killpg(pid, SIGKILL) }
        }
    }

    /// For quitting the app: cancel every runner, let none start any more, and
    /// wait (about a second at most) until the children are gone.
    public static func terminateAll() {
        let registry = Registry.shared
        registry.close().forEach { $0.cancel() }
        if registry.waitUntilEmpty(1) { return }
        registry.close().forEach { $0.kill() }
        _ = registry.waitUntilEmpty(0.5)
    }

    /// Undo the effect of `terminateAll` on later starts. For tests.
    static func allowStarts() {
        Registry.shared.open()
    }

    private func kill() {
        lock.lock()
        defer { lock.unlock() }
        if let pid, !exited { killpg(pid, SIGKILL) }
    }

    public func run(_ executable: URL, _ arguments: [String],
                    onLine: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Result {
        try await withCheckedThrowingContinuation { continuation in
            let state = StreamState(onLine: onLine)
            let child: pid_t
            let outFD: Int32
            let errFD: Int32

            // Launching and recording the pid happen under the lock, so a
            // cancel lands either before the launch or on a known process.
            lock.lock()
            if cancelled || pid != nil || !Registry.shared.insert(self) {
                lock.unlock()
                continuation.resume(throwing: Cancelled())
                return
            }
            do {
                (child, outFD, errFD) = try Self.spawn(executable, arguments, environment)
            } catch {
                Registry.shared.remove(self)
                lock.unlock()
                continuation.resume(throwing: error)
                return
            }
            pid = child
            lock.unlock()

            let readers = DispatchGroup()
            Self.pump(outFD, group: readers) { state.appendOut($0) }
            Self.pump(errFD, group: readers) { state.appendErr($0) }

            DispatchQueue.global(qos: .utility).async { [self] in
                // Wait without reaping: while the child is a zombie its id
                // cannot be reused, so signalling the group stays safe.
                var info = siginfo_t()
                while waitid(P_PID, id_t(child), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}

                lock.lock()
                exited = true
                let wasCancelled = cancelled
                // Whatever the cancelled child left running must not finish the job.
                if wasCancelled { killpg(child, SIGKILL) }
                lock.unlock()
                Registry.shared.remove(self)

                var raw: Int32 = 0
                while waitpid(child, &raw, 0) == -1, errno == EINTR {}
                let status = raw & 0x7f == 0 ? (raw >> 8) & 0xff : 128 + (raw & 0x7f)

                // The pipes close once every process holding them is gone. Don't
                // wait forever for a stray grandchild that keeps one open.
                _ = readers.wait(timeout: .now() + (wasCancelled ? 2 : 10))
                let (lines, stderr) = state.finish()
                if wasCancelled {
                    continuation.resume(throwing: Cancelled())
                } else {
                    continuation.resume(returning: Result(status: status, lines: lines, stderr: stderr))
                }
            }
        }
    }

    // MARK: Launching

    private static func spawn(_ executable: URL, _ arguments: [String],
                              _ environment: [String: String]) throws -> (pid_t, Int32, Int32) {
        var out: [Int32] = [-1, -1]
        var err: [Int32] = [-1, -1]
        guard pipe(&out) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EMFILE) }
        guard pipe(&err) == 0 else {
            close(out[0]); close(out[1])
            throw POSIXError(.init(rawValue: errno) ?? .EMFILE)
        }

        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&actions, out[1], 1)
        posix_spawn_file_actions_adddup2(&actions, err[1], 2)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Signals the app ignores or blocks would otherwise stay ignored in
        // the child, which then could not be cancelled.
        var defaults = sigset_t()
        sigfillset(&defaults)
        posix_spawnattr_setsigdefault(&attributes, &defaults)
        var mask = sigset_t()
        sigemptyset(&mask)
        posix_spawnattr_setsigmask(&attributes, &mask)
        // Its own process group, and none of the app's other descriptors.
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(
            POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
                | POSIX_SPAWN_CLOEXEC_DEFAULT))

        let argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) } + [nil]
        let envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var child: pid_t = 0
        let code = posix_spawn(&child, executable.path, &actions, &attributes, argv, envp)
        close(out[1])
        close(err[1])
        guard code == 0 else {
            close(out[0])
            close(err[0])
            throw POSIXError(.init(rawValue: code) ?? .ENOENT)
        }
        return (child, out[0], err[0])
    }

    /// Read a pipe to its end on a background thread.
    private static func pump(_ fd: Int32, group: DispatchGroup, into sink: @escaping @Sendable (Data) -> Void) {
        DispatchQueue.global(qos: .utility).async(group: group) {
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)
            while true {
                let count = read(fd, &buffer, buffer.count)
                if count > 0 {
                    sink(Data(buffer[0..<count]))
                } else if count == 0 || errno != EINTR {
                    break
                }
            }
            close(fd)
        }
    }

    /// The runners with a live child, for `terminateAll`.
    private final class Registry: @unchecked Sendable {
        static let shared = Registry()
        private let condition = NSCondition()
        private var running: [ObjectIdentifier: ProcessRunner] = [:]
        private var closed = false

        /// False once the app is quitting: the process must not start.
        func insert(_ runner: ProcessRunner) -> Bool {
            condition.lock()
            defer { condition.unlock() }
            if closed { return false }
            running[ObjectIdentifier(runner)] = runner
            return true
        }

        func remove(_ runner: ProcessRunner) {
            condition.lock()
            running[ObjectIdentifier(runner)] = nil
            condition.broadcast()
            condition.unlock()
        }

        /// Refuse new runners and return the running ones. They are signalled
        /// outside this lock: a runner takes it while holding its own.
        func close() -> [ProcessRunner] {
            condition.lock()
            defer { condition.unlock() }
            closed = true
            return Array(running.values)
        }

        func open() {
            condition.lock()
            closed = false
            condition.unlock()
        }

        func waitUntilEmpty(_ timeout: TimeInterval) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            condition.lock()
            defer { condition.unlock() }
            while !running.isEmpty, condition.wait(until: deadline) {}
            return running.isEmpty
        }
    }

    /// Buffers pipe output; both pipes and the exit handler call in from
    /// different threads, so everything goes through one lock.
    private final class StreamState: @unchecked Sendable {
        private let lock = NSLock()
        private var pending = Data()
        private var lines: [String] = []
        private var errData = Data()
        private var finished = false
        private let onLine: @Sendable (String) -> Void

        init(onLine: @escaping @Sendable (String) -> Void) { self.onLine = onLine }

        func appendOut(_ data: Data) {
            lock.lock()
            guard !finished else { lock.unlock(); return }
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
            lock.lock()
            if !finished { errData.append(data) }
            lock.unlock()
        }

        func finish() -> ([String], String) {
            lock.lock()
            finished = true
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

/// Everything one run starts goes through its scope, so a cancel also covers
/// the moments between two processes and processes that have not started yet.
public final class RunScope: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var current: ProcessRunner?

    public init() {}

    public var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    public func cancel() {
        lock.lock()
        cancelled = true
        let running = current
        lock.unlock()
        running?.cancel()
    }

    /// Run a process as part of this run. Throws `ProcessRunner.Cancelled`
    /// without starting anything once the run was cancelled.
    public func run(_ executable: URL, _ arguments: [String], environment: [String: String],
                    onLine: @escaping @Sendable (String) -> Void = { _ in }) async throws -> ProcessRunner.Result {
        let runner = ProcessRunner(environment: environment)
        guard adopt(runner) else { throw ProcessRunner.Cancelled() }
        defer { release(runner) }
        return try await runner.run(executable, arguments, onLine: onLine)
    }

    private func adopt(_ runner: ProcessRunner) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled { return false }
        current = runner
        return true
    }

    private func release(_ runner: ProcessRunner) {
        lock.lock()
        defer { lock.unlock() }
        if current === runner { current = nil }
    }
}
