import Foundation
import XCTest
@testable import DownloadKit

/// A fresh folder per test, removed afterwards.
func makeScratch(_ test: XCTestCase) throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("yt2p-tests-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    test.addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
    return folder
}

@discardableResult
func writeScript(_ body: String, to file: URL) throws -> URL {
    try ("#!/bin/bash\n" + body).write(to: file, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
    return file
}

func isAlive(_ pid: pid_t) -> Bool {
    kill(pid, 0) == 0
}

/// Poll until `condition` holds; false when it never did.
func eventually(timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(nanoseconds: 10_000_000)
    }
    return condition()
}

func permissions(of file: URL) -> Int {
    var info = stat()
    guard stat(file.path, &info) == 0 else { return -1 }
    return Int(info.st_mode & 0o777)
}

func findTool(_ name: String) -> URL? {
    ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"]
        .map { URL(fileURLWithPath: $0).appendingPathComponent(name) }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }
}
