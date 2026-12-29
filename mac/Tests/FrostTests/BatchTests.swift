import XCTest
import FrostCore

final class BatchTests: XCTestCase {
    let sample = "https://www.youtube.com/watch?v=_OytzY4b9gE and https://www.youtube.com/watch?v=YYVZJndurZs"

    func testScreenshot() {
        let videos = Links.parse(sample)
        XCTAssertEqual(videos.map(\.id), ["_OytzY4b9gE", "YYVZJndurZs"])
    }
    func testVariants() {
        let text = "https://m.youtube.com/watch?list=123&v=_OytzY4b9gE&t=34 youtu.be/_OytzY4b9gE " +
                   "youtube.com/shorts/YYVZJndurZs, https://youtube.com/live/YYVZJndurZs"
        XCTAssertEqual(Links.parse(text).map(\.id), ["_OytzY4b9gE", "YYVZJndurZs"])
    }
    func testRejectsInvalid() {
        XCTAssertEqual(Links.parse("bad.example/youtu.be/YYVZJndurZs youtu.be/short youtu.be/YYVZJndurZs0"), [])
    }
    func testSingleRetryAndLateEvent() {
        var b = Batch()
        let clips = b.start(sample)
        let first = b.run
        b.update(clips[0].id, run: first, status: .saved)
        b.update(clips[1].id, run: first, status: .failed("Timeout"))
        XCTAssertEqual(b.retry(clips).map(\.id), [clips[1].id])
        b.update(clips[1].id, run: first, status: .saved)
        XCTAssertEqual(b.saved, 1)
        XCTAssertTrue(b.busy)
        b.update(clips[1].id, run: b.run, status: .saved)
        XCTAssertTrue(b.complete)
        XCTAssertTrue(b.retry(clips).isEmpty)
    }
    func testSignIn() {
        var b = Batch()
        let clips = b.start(sample)
        b.update(clips[0].id, run: b.run, status: .signIn)
        b.update(clips[1].id, run: b.run, status: .failed("Network"))
        XCTAssertEqual(b.retry(b.paused).map(\.id), [clips[0].id])
        XCTAssertEqual(b.failed.count, 1)
        XCTAssertTrue(b.retry(b.failed).isEmpty)
    }
    func testCancellationAndProgress() {
        var b = Batch()
        let clips = b.start(sample)
        let run = b.run
        b.update(clips[0].id, run: run, status: .working(0.5))
        XCTAssertEqual(b.progress, 0.25)
        b.cancel()
        b.update(clips[0].id, run: run, status: .saved)
        XCTAssertFalse(b.busy)
        XCTAssertEqual(b.failed.count, 2)
    }
    func testAddQueuesThenStarts() {
        var b = Batch()
        XCTAssertTrue(b.add("youtu.be/_OytzY4b9gE").isEmpty)   // nothing running: just listed
        XCTAssertEqual(b.queued.count, 1)
        XCTAssertFalse(b.busy)
        XCTAssertTrue(b.add("youtu.be/_OytzY4b9gE").isEmpty)   // duplicates are ignored
        XCTAssertEqual(b.items.count, 1)
        XCTAssertEqual(b.retry(b.queued).map(\.id), ["_OytzY4b9gE"])
        XCTAssertTrue(b.busy)
    }
    func testAddJoinsRunningBatch() {
        var b = Batch()
        b.add("youtu.be/_OytzY4b9gE")
        b.retry(b.queued)
        let run = b.run
        XCTAssertEqual(b.add("youtu.be/YYVZJndurZs").map(\.id), ["YYVZJndurZs"])
        XCTAssertEqual(b.run, run)                               // same run, no restart
        XCTAssertTrue(b.queued.isEmpty)
        b.update("_OytzY4b9gE", run: run, status: .saved)
        b.update("YYVZJndurZs", run: run, status: .saved)
        XCTAssertTrue(b.complete)
    }
    func testRemoveClearAndDescribe() {
        var b = Batch()
        b.add(sample)
        b.describe("_OytzY4b9gE", title: "First")
        XCTAssertEqual(b.items[0].title, "First")
        b.remove("_OytzY4b9gE")
        XCTAssertEqual(b.items.map(\.id), ["YYVZJndurZs"])
        b.retry(b.queued)
        b.remove("YYVZJndurZs")                                  // busy clips stay
        b.clear()                                                // and so does a running list
        XCTAssertEqual(b.items.count, 1)
        b.update("YYVZJndurZs", run: b.run, status: .saved)
        b.clear()
        XCTAssertTrue(b.items.isEmpty)
    }
}
