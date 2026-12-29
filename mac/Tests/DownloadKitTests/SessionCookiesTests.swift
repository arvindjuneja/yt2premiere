import XCTest
@testable import DownloadKit

final class SessionCookiesTests: XCTestCase {
    private let dummy = "# Netscape HTTP Cookie File\n.example.invalid\tTRUE\t/\tTRUE\t0\tname\tvalue\n"

    func testStoredPrivately() throws {
        let cookies = SessionCookies(directory: try makeScratch(self).appendingPathComponent("new/dir"))
        XCTAssertFalse(cookies.available)
        XCTAssertTrue(cookies.store(dummy))
        XCTAssertTrue(cookies.available)
        XCTAssertEqual(permissions(of: cookies.file), 0o600)
        XCTAssertEqual(try String(contentsOf: cookies.file, encoding: .utf8), dummy)
    }

    /// A file that is already there, readable by everyone, must not stay so.
    func testReplacesAnExistingReadableFile() throws {
        let cookies = SessionCookies(directory: try makeScratch(self))
        try "old".write(to: cookies.file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: cookies.file.path)

        let previous = umask(0)  // even with the most permissive umask
        defer { umask(previous) }
        XCTAssertTrue(cookies.store(dummy))
        XCTAssertEqual(permissions(of: cookies.file), 0o600)
        XCTAssertEqual(try String(contentsOf: cookies.file, encoding: .utf8), dummy)

        XCTAssertTrue(cookies.store("second"))
        XCTAssertEqual(permissions(of: cookies.file), 0o600)
        XCTAssertEqual(try String(contentsOf: cookies.file, encoding: .utf8), "second")
        // Nothing but the cookie file is left in the folder.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(
            atPath: cookies.file.deletingLastPathComponent().path), [cookies.file.lastPathComponent])
    }

    func testForgetRemovesFileAndLeftovers() throws {
        let folder = try makeScratch(self)
        let cookies = SessionCookies(directory: folder)
        XCTAssertTrue(cookies.store(dummy))
        let leftover = folder.appendingPathComponent(".extension-cookies.txt.ABC")
        let unrelated = folder.appendingPathComponent("settings.json")
        try "x".write(to: leftover, atomically: true, encoding: .utf8)
        try "x".write(to: unrelated, atomically: true, encoding: .utf8)

        cookies.forget()
        XCTAssertFalse(cookies.available)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["settings.json"])
        cookies.forget()  // nothing there: no error
    }

    /// yt-dlp writes back to the file it was given; that must not replace
    /// cookies the extension has sent since, nor bring deleted ones back.
    func testLentCopyIsSeparate() throws {
        let cookies = SessionCookies(directory: try makeScratch(self))
        XCTAssertNil(cookies.lend())
        XCTAssertTrue(cookies.store("old"))
        let copy = try XCTUnwrap(cookies.lend())
        XCTAssertEqual(permissions(of: copy), 0o600)
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "old")

        XCTAssertTrue(cookies.store("new"))
        try Data("old, written back".utf8).write(to: copy)
        XCTAssertEqual(try String(contentsOf: cookies.file, encoding: .utf8), "new")

        cookies.forget()
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertFalse(cookies.available)
    }

    func testStoreFailsWithoutAFolder() throws {
        let file = try makeScratch(self).appendingPathComponent("plain-file")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertFalse(SessionCookies(directory: file).store(dummy))
    }
}
