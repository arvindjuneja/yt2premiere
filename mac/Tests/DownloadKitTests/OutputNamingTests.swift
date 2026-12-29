import XCTest
@testable import DownloadKit

final class OutputNamingTests: XCTestCase {
    private func touch(_ name: String, in folder: URL, _ text: String = "x") throws -> URL {
        let file = folder.appendingPathComponent(name)
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file
    }

    func testCleanName() {
        let folder = URL(fileURLWithPath: "/tmp/out")
        XCTAssertEqual(OutputNaming.clean(folder.appendingPathComponent("My Clip [abc].mp4"), id: "abc")?.lastPathComponent,
                       "My Clip.mp4")
        // Brackets that are part of the title stay.
        XCTAssertEqual(OutputNaming.clean(folder.appendingPathComponent("Live [4K] [abc].mp4"), id: "abc")?.lastPathComponent,
                       "Live [4K].mp4")
        XCTAssertNil(OutputNaming.clean(folder.appendingPathComponent("My Clip.mp4"), id: "abc"))
        XCTAssertNil(OutputNaming.clean(folder.appendingPathComponent(" [abc].mp4"), id: "abc"), "an empty title keeps the ID")
    }

    func testSettleRenamesAndTags() throws {
        let folder = try makeScratch(self)
        let file = try touch("Clip [abc].mp4", in: folder)
        let final = OutputNaming.settle(file, id: "abc", tag: "abc")
        XCTAssertEqual(final.lastPathComponent, "Clip.mp4")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["Clip.mp4"])
        XCTAssertEqual(OutputNaming.tag(of: final), "abc")
    }

    func testSettleAudio() throws {
        let folder = try makeScratch(self)
        let first = OutputNaming.settle(try touch("Clip [abc].audio.mp3", in: folder), id: "abc", tag: "abc")
        XCTAssertEqual(first.lastPathComponent, "Clip.mp3")
        let second = OutputNaming.settle(try touch("Clip [def].audio.mp3", in: folder), id: "def", tag: "def")
        XCTAssertEqual(second.lastPathComponent, "Clip [def].mp3")
    }

    func testSettleNeverReplaces() throws {
        let folder = try makeScratch(self)
        let taken = try touch("Clip.mp4", in: folder, "first")
        let file = try touch("Clip [def].mp4", in: folder, "second")
        let final = OutputNaming.settle(file, id: "def", tag: "def")
        XCTAssertEqual(final.lastPathComponent, "Clip [def].mp4")
        XCTAssertEqual(try String(contentsOf: taken, encoding: .utf8), "first")
        XCTAssertEqual(try String(contentsOf: final, encoding: .utf8), "second")
        XCTAssertEqual(OutputNaming.tag(of: final), "def")
        XCTAssertNil(OutputNaming.tag(of: taken))
    }

    func testExistingFindsByTagAndKind() throws {
        let folder = try makeScratch(self)
        XCTAssertNil(OutputNaming.existing(id: "abc", ext: "mp4", in: folder))
        _ = try touch("Untagged.mp4", in: folder)
        let video = OutputNaming.settle(try touch("Clip [abc].mp4", in: folder), id: "abc", tag: "abc")
        let other = OutputNaming.settle(try touch("Other [def].mp4", in: folder), id: "def", tag: "def")

        XCTAssertEqual(OutputNaming.existing(id: "abc", ext: "mp4", in: folder)?.lastPathComponent, video.lastPathComponent)
        XCTAssertEqual(OutputNaming.existing(id: "def", ext: "mp4", in: folder)?.lastPathComponent, other.lastPathComponent)
        XCTAssertNil(OutputNaming.existing(id: "abc", ext: "mp3", in: folder), "the video is not the audio")
        XCTAssertNil(OutputNaming.existing(id: "zzz", ext: "mp4", in: folder))

        // Renamed by the user: still found. Deleted: gone.
        let renamed = folder.appendingPathComponent("Renamed by me.mp4")
        try FileManager.default.moveItem(at: video, to: renamed)
        XCTAssertEqual(OutputNaming.existing(id: "abc", ext: "mp4", in: folder)?.lastPathComponent, "Renamed by me.mp4")
        try FileManager.default.removeItem(at: renamed)
        XCTAssertNil(OutputNaming.existing(id: "abc", ext: "mp4", in: folder))
        XCTAssertNil(OutputNaming.existing(id: "abc", ext: "mp4", in: folder.appendingPathComponent("missing")))
    }
}
