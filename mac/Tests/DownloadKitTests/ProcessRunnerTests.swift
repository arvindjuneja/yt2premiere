import XCTest
@testable import DownloadKit

final class ProcessRunnerTests: XCTestCase {
    private let sh = URL(fileURLWithPath: "/bin/bash")

    func testOutputAndStatus() async throws {
        let seen = Lines()
        let result = try await ProcessRunner().run(sh, ["-c", "echo one; printf 'two\\rthree'; echo oops >&2; exit 3"]) {
            seen.add($0)
        }
        XCTAssertEqual(result.status, 3)
        XCTAssertEqual(result.lines, ["one", "two", "three"])
        XCTAssertEqual(seen.all, ["one", "two", "three"])
        XCTAssertEqual(result.stderr, "oops\n")
    }

    func testEnvironmentAndMissingExecutable() async throws {
        let result = try await ProcessRunner(environment: ["GREETING": "hi"]).run(sh, ["-c", "echo $GREETING"])
        XCTAssertEqual(result.lines, ["hi"])
        do {
            _ = try await ProcessRunner().run(URL(fileURLWithPath: "/nonexistent/tool"), [])
            XCTFail("expected an error")
        } catch {
            XCTAssertFalse(error is ProcessRunner.Cancelled)
        }
    }

    /// yt-dlp starts ffmpeg; cancelling must stop both.
    func testCancelStopsChildAndGrandchild() async throws {
        let runner = ProcessRunner()
        let pids = Lines()
        let task = Task {
            try await runner.run(sh, ["-c", "sleep 300 & echo $!; echo $$; wait"]) { pids.add($0) }
        }
        let started = await eventually { pids.all.count == 2 }
        XCTAssertTrue(started)
        let all = pids.all.compactMap { pid_t($0) }
        XCTAssertTrue(all.allSatisfy(isAlive))

        runner.cancel()
        do {
            _ = try await task.value
            XCTFail("expected Cancelled")
        } catch {
            XCTAssertTrue(error is ProcessRunner.Cancelled)
        }
        let gone = await eventually { !all.contains(where: isAlive) }
        XCTAssertTrue(gone, "child or grandchild survived the cancel")
    }

    /// A child that ignores SIGTERM is killed after the grace period.
    func testCancelKillsStubbornChild() async throws {
        let runner = ProcessRunner()
        let pids = Lines()
        let task = Task {
            try await runner.run(sh, ["-c", "trap '' TERM; echo $$; while :; do sleep 1; done"]) { pids.add($0) }
        }
        let started = await eventually { pids.all.count == 1 }
        XCTAssertTrue(started)
        let begun = Date()
        runner.cancel()
        _ = try? await task.value
        XCTAssertLessThan(Date().timeIntervalSince(begun), ProcessRunner.grace + 3)
        let pid = pid_t(pids.all[0])!
        let gone = await eventually { !isAlive(pid) }
        XCTAssertTrue(gone)
    }

    func testCancelBeforeStartNeverLaunches() async throws {
        let folder = try makeScratch(self)
        let marker = folder.appendingPathComponent("ran")
        let runner = ProcessRunner()
        runner.cancel()
        do {
            _ = try await runner.run(sh, ["-c", "touch '\(marker.path)'"])
            XCTFail("expected Cancelled")
        } catch {
            XCTAssertTrue(error is ProcessRunner.Cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    /// The app ignores SIGTERM itself (a dispatch source handles it); children
    /// must still die from it.
    func testChildDoesNotInheritIgnoredSignals() async throws {
        let previous = signal(SIGTERM, SIG_IGN)
        defer { signal(SIGTERM, previous) }
        let runner = ProcessRunner()
        let pids = Lines()
        let task = Task { try await runner.run(sh, ["-c", "echo $$; exec sleep 300"]) { pids.add($0) } }
        let started = await eventually { pids.all.count == 1 }
        XCTAssertTrue(started)
        let begun = Date()
        runner.cancel()
        _ = try? await task.value
        XCTAssertLessThan(Date().timeIntervalSince(begun), 1.5, "SIGTERM was ignored; only the later SIGKILL worked")
    }

    func testTerminateAll() async throws {
        let pids = Lines()
        let task = Task { try await ProcessRunner().run(sh, ["-c", "sleep 300 & echo $!; wait"]) { pids.add($0) } }
        let started = await eventually { pids.all.count == 1 }
        XCTAssertTrue(started)
        defer { ProcessRunner.allowStarts() }
        ProcessRunner.terminateAll()
        do {
            _ = try await task.value
            XCTFail("expected Cancelled")
        } catch {
            XCTAssertTrue(error is ProcessRunner.Cancelled)
        }
        let child = pid_t(pids.all[0])!
        let gone = await eventually { !isAlive(child) }
        XCTAssertTrue(gone)

        // The next step of the same download must not outlive the app.
        do {
            _ = try await ProcessRunner().run(sh, ["-c", "true"])
            XCTFail("a process started while quitting")
        } catch {
            XCTAssertTrue(error is ProcessRunner.Cancelled)
        }
    }

    /// Nobody is left to send a later SIGKILL once the app has quit.
    func testTerminateAllWaitsForStubbornChildren() async throws {
        let pids = Lines()
        let task = Task {
            try await ProcessRunner().run(sh, ["-c", "trap '' TERM; echo $$; while :; do sleep 0.2; done"]) { pids.add($0) }
        }
        let started = await eventually { pids.all.count == 1 }
        XCTAssertTrue(started)
        defer { ProcessRunner.allowStarts() }
        let begun = Date()
        ProcessRunner.terminateAll()
        XCTAssertLessThan(Date().timeIntervalSince(begun), 1.8)
        let pid = pid_t(pids.all[0])!
        let gone = await eventually(timeout: 0.3) { !isAlive(pid) }
        XCTAssertTrue(gone, "still running when the app would exit")
        _ = try? await task.value
    }

    /// Cancels at random moments around the launch: always `Cancelled`, never a survivor.
    func testCancelRacingTheStart() async throws {
        let folder = try makeScratch(self)
        for round in 0..<150 {
            let runner = ProcessRunner()
            let task = Task { try await runner.run(sh, ["-c", "echo $$ > '\(folder.path)/\(round)'; sleep 300"]) }
            let delay = UInt32.random(in: 0..<6000)
            await Task.detached { usleep(delay); runner.cancel() }.value
            do {
                _ = try await task.value
                XCTFail("expected Cancelled")
            } catch {
                XCTAssertTrue(error is ProcessRunner.Cancelled)
            }
        }
        for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) {
            let text = try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
            if let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) { XCTAssertFalse(isAlive(pid)) }
        }
    }

    // MARK: RunScope

    func testScopeCancelCoversLaterProcesses() async throws {
        let folder = try makeScratch(self)
        let marker = folder.appendingPathComponent("ran")
        let scope = RunScope()

        // Between two processes: the first has ended, the second not begun.
        let first = try await scope.run(sh, ["-c", "echo done"], environment: [:])
        XCTAssertEqual(first.lines, ["done"])
        scope.cancel()
        XCTAssertTrue(scope.isCancelled)
        do {
            _ = try await scope.run(sh, ["-c", "touch '\(marker.path)'"], environment: [:])
            XCTFail("expected Cancelled")
        } catch {
            XCTAssertTrue(error is ProcessRunner.Cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
    }

    func testScopeCancelStopsRunningProcess() async throws {
        let scope = RunScope()
        let pids = Lines()
        let task = Task {
            try await scope.run(self.sh, ["-c", "sleep 300 & echo $!; wait"], environment: [:]) { pids.add($0) }
        }
        let started = await eventually { pids.all.count == 1 }
        XCTAssertTrue(started)
        scope.cancel()
        do {
            _ = try await task.value
            XCTFail("expected Cancelled")
        } catch {
            XCTAssertTrue(error is ProcessRunner.Cancelled)
        }
        let child = pid_t(pids.all[0])!
        let gone = await eventually { !isAlive(child) }
        XCTAssertTrue(gone)
    }
}

final class Lines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []

    func add(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }

    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}
