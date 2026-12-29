import XCTest
import FrostCore
import FrostUI
@testable import DownloadKit

/// The panel's model wired to the queue runner, with downloads the test
/// finishes by hand.
@MainActor
final class QueueRunnerTests: XCTestCase {
    private let a = "aaaaaaaaaaa", b = "bbbbbbbbbbb", c = "ccccccccccc", d = "ddddddddddd"

    private func link(_ ids: String...) -> String {
        ids.map { "https://youtu.be/" + $0 }.joined(separator: "\n")
    }

    /// Downloads that stay "in flight" until the test ends them.
    @MainActor
    private final class Stub {
        var started: [String] = []
        var cookies: [String: String] = [:]
        var scopes: [String: RunScope] = [:]
        var running = 0
        var mostAtOnce = 0
        var prepared = 0
        var notReady: QueueRunner.NotReady?
        private var holdPrepare = false
        private var pendingPrepare: CheckedContinuation<Void, Never>?
        private var pending: [String: CheckedContinuation<Downloader.Outcome, Never>] = [:]

        func download(_ clip: Clip, _ options: ExportOptions, _ scope: RunScope) async -> Downloader.Outcome {
            started.append(clip.id)
            cookies[clip.id] = options.cookies
            scopes[clip.id] = scope
            running += 1
            mostAtOnce = max(mostAtOnce, running)
            let outcome = await withCheckedContinuation { pending[clip.id] = $0 }
            running -= 1
            return outcome
        }

        func prepare() async -> QueueRunner.NotReady? {
            prepared += 1
            if holdPrepare { await withCheckedContinuation { pendingPrepare = $0 } }
            return notReady
        }

        func blockPrepare() { holdPrepare = true }
        func releasePrepare() {
            holdPrepare = false
            pendingPrepare?.resume()
            pendingPrepare = nil
        }

        var inFlight: [String] { pending.keys.sorted() }

        func finish(_ id: String, _ outcome: Downloader.Outcome) {
            pending.removeValue(forKey: id)?.resume(returning: outcome)
        }
    }

    private func makeRig() -> (FrostModel, Stub, QueueRunner) {
        let model = FrostModel()
        let stub = Stub()
        let runner = QueueRunner(
            model: model,
            prepare: { await stub.prepare() },
            download: { clip, options, _, scope in await stub.download(clip, options, scope) })
        model.onRun = { runner.enqueue($0) }
        model.onCancel = { runner.cancel($0) }
        return (model, stub, runner)
    }

    private func status(_ model: FrostModel, _ id: String) -> Clip.Status? {
        model.batch.items.first { $0.id == id }?.status
    }

    private func wait(_ condition: @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = Date().addingTimeInterval(5)
        while !condition(), Date() < deadline { try? await Task.sleep(nanoseconds: 2_000_000) }
        XCTAssertTrue(condition(), "timed out", file: file, line: line)
    }

    private let saved = Downloader.Outcome.saved(URL(fileURLWithPath: "/tmp/x.mp4"))

    // MARK: Order

    func testClipsRunOneAtATimeIncludingLateAdditions() async {
        let (model, stub, runner) = makeRig()
        model.add(link(a, b))
        model.submit()
        await wait { stub.inFlight == [self.a] }
        XCTAssertEqual(status(model, b), .waiting)

        model.add(link(c))                       // joins the running batch
        XCTAssertEqual(status(model, c), .waiting)
        stub.finish(a, saved)
        await wait { stub.inFlight == [self.b] }
        stub.finish(b, .failed("Private video")) // one failure does not stop the rest
        await wait { stub.inFlight == [self.c] }
        stub.finish(c, saved)
        await runner.idle()

        XCTAssertEqual(stub.started, [a, b, c])
        XCTAssertEqual(stub.mostAtOnce, 1)
        XCTAssertEqual(status(model, a), .saved)
        XCTAssertEqual(status(model, b), .failed("Private video"))
        XCTAssertEqual(status(model, c), .saved)
        XCTAssertFalse(model.batch.busy)
    }

    // MARK: Bot check

    /// An early request ends in a sign-in while a later one shares its run:
    /// the later clips must pause too instead of each hitting the bot check.
    func testSignInPausesLaterRequestsOfTheSameRun() async {
        let (model, stub, runner) = makeRig()
        model.add(link(a, b))
        model.submit()
        await wait { stub.inFlight == [self.a] }
        model.add(link(c))
        model.add(link(d))

        stub.finish(a, .signIn)
        await runner.idle()
        XCTAssertEqual(stub.started, [a], "clips behind the bot check were still tried")
        for id in [a, b, c, d] { XCTAssertEqual(status(model, id), .signIn, id) }
        XCTAssertFalse(model.batch.busy)
        XCTAssertEqual(model.primary, "Retry with Firefox cookies")

        // Retrying allows cookies for this run only; a clip that joins the
        // retry downloads with the same permission.
        model.submit()
        await wait { stub.inFlight == [self.a] }
        XCTAssertEqual(stub.cookies[a], "Firefox")
        let late = "eeeeeeeeeee"
        model.add(link(late))
        for id in [a, b, c, d, late] {
            await wait { stub.inFlight == [id] }
            XCTAssertEqual(stub.cookies[id], "Firefox", id)
            stub.finish(id, saved)
        }
        await runner.idle()
        XCTAssertTrue(model.batch.complete)
        XCTAssertEqual(model.options.cookies, "Off", "the saved option must not change")
        XCTAssertEqual(stub.mostAtOnce, 1)

        // The permission ended with that run.
        model.clear()
        model.add(link(a))
        model.submit()
        await wait { stub.inFlight == [self.a] }
        XCTAssertEqual(stub.cookies[a], "Off")
        stub.finish(a, saved)
        await runner.idle()
    }

    func testProblemForAllFailsLaterRequestsToo() async {
        let (model, stub, runner) = makeRig()
        model.add(link(a, b))
        model.submit()
        await wait { stub.inFlight == [self.a] }
        model.add(link(c))
        stub.finish(a, .failedForAll("Couldn't read Chrome cookies"))
        await runner.idle()
        XCTAssertEqual(stub.started, [a])
        for id in [a, b, c] { XCTAssertEqual(status(model, id), .failed("Couldn't read Chrome cookies"), id) }

        // Retrying one row works and leaves the others alone.
        model.retry([model.batch.items[1]])
        await wait { stub.inFlight == [self.b] }
        stub.finish(b, saved)
        await runner.idle()
        XCTAssertEqual(status(model, b), .saved)
        XCTAssertEqual(status(model, c), .failed("Couldn't read Chrome cookies"))
    }

    /// The extension delivers cookies after a bot check: the paused clips go
    /// on with the saved options (no browser cookies).
    func testResumePaused() async {
        let (model, stub, runner) = makeRig()
        model.add(link(a, b))
        model.submit()
        await wait { stub.inFlight == [self.a] }
        stub.finish(a, .signIn)
        await runner.idle()

        model.resumePaused()
        for id in [a, b] {
            await wait { stub.inFlight == [id] }
            XCTAssertEqual(stub.cookies[id], "Off")
            stub.finish(id, saved)
        }
        await runner.idle()
        XCTAssertTrue(model.batch.complete)
    }

    // MARK: Cancel

    func testCancelWithSeveralQueuedRequests() async {
        let (model, stub, runner) = makeRig()
        model.add(link(a, b))
        model.submit()
        await wait { stub.inFlight == [self.a] }
        model.add(link(c))
        model.add(link(d))
        let scope = stub.scopes[a]!
        XCTAssertFalse(scope.isCancelled)

        model.submit()                           // "Cancel downloads"
        XCTAssertTrue(scope.isCancelled, "the running process was not told to stop")
        for id in [a, b, c, d] { XCTAssertEqual(status(model, id), .failed("Cancelled"), id) }

        // A late result from the cancelled download changes nothing.
        stub.finish(a, saved)
        await runner.idle()
        XCTAssertEqual(stub.started, [a], "a cancelled request still started a download")
        XCTAssertEqual(status(model, a), .failed("Cancelled"))

        // The queue is not stuck: a retry runs, on a fresh scope.
        model.submit()                           // "Retry 4 downloads"
        for id in [a, b, c, d] {
            await wait { stub.inFlight == [id] }
            XCTAssertFalse(stub.scopes[id]!.isCancelled)
            stub.finish(id, saved)
        }
        await runner.idle()
        XCTAssertTrue(model.batch.complete)
    }

    /// Cancel and retry at once, while the cancelled download is still
    /// winding down: the retry waits for it and then runs.
    func testRetryRightAfterCancel() async {
        let (model, stub, runner) = makeRig()
        model.add(link(a, b))
        model.submit()
        await wait { stub.inFlight == [self.a] }
        let first = stub.scopes[a]!

        model.submit()                           // cancel
        model.submit()                           // retry, old download still in flight
        XCTAssertEqual(status(model, a), .waiting)
        XCTAssertEqual(stub.started, [a])
        stub.finish(a, .cancelled)               // the old process is gone now
        await wait { stub.started == [self.a, self.a] }
        XCTAssertFalse(stub.scopes[a]! === first)
        XCTAssertFalse(stub.scopes[a]!.isCancelled)
        stub.finish(a, saved)
        await wait { stub.inFlight == [self.b] }
        stub.finish(b, saved)
        await runner.idle()
        XCTAssertTrue(model.batch.complete)
        XCTAssertEqual(stub.mostAtOnce, 1)
    }

    /// A cancel that lands before any process exists (the tools are still
    /// being checked or installed).
    func testCancelBeforeAnythingStarted() async {
        let (model, stub, runner) = makeRig()
        stub.blockPrepare()
        model.add(link(a, b))
        model.submit()
        await wait { stub.prepared == 1 }
        model.submit()                           // cancel
        stub.releasePrepare()
        await runner.idle()
        XCTAssertTrue(stub.started.isEmpty)
        for id in [a, b] { XCTAssertEqual(status(model, id), .failed("Cancelled"), id) }
    }

    func testMissingToolsFailTheRequest() async {
        let (model, stub, runner) = makeRig()
        stub.notReady = .init(reason: "ffmpeg is missing", notice: "Install ffmpeg")
        model.add(link(a, b))
        model.submit()
        await runner.idle()
        XCTAssertTrue(stub.started.isEmpty)
        for id in [a, b] { XCTAssertEqual(status(model, id), .failed("ffmpeg is missing"), id) }
        XCTAssertEqual(model.notice, "Install ffmpeg")
    }
}
