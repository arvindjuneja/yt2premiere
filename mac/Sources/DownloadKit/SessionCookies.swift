import Foundation

/// The YouTube cookies handed over by the browser extension. They live in one
/// private file, only while the app runs.
public struct SessionCookies: Sendable {
    public let file: URL

    public init(directory: URL, name: String = "extension-cookies.txt") {
        file = directory.appendingPathComponent(name)
    }

    public var available: Bool { FileManager.default.fileExists(atPath: file.path) }

    private var stagingPrefix: String { "." + file.lastPathComponent + "." }

    /// Replace the stored cookies. The text is written to a new file that is
    /// private (0600) from the moment it exists and then renamed into place,
    /// so the cookies are never readable by others, not even briefly, and a
    /// file that was already there never lends its permissions.
    @discardableResult public func store(_ text: String) -> Bool {
        let directory = file.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appendingPathComponent(stagingPrefix + UUID().uuidString)

        guard Self.writePrivately(text, to: staging) else { return false }
        guard rename(staging.path, file.path) == 0 else {
            unlink(staging.path)
            return false
        }
        return true
    }

    /// Create `target`, which must not exist yet, readable by the owner only.
    private static func writePrivately(_ text: String, to target: URL) -> Bool {
        let fd = open(target.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return false }
        var written = fchmod(fd, 0o600) == 0
        if written {
            written = Array(text.utf8).withUnsafeBytes { bytes in
                var offset = 0
                while offset < bytes.count {
                    let count = write(fd, bytes.baseAddress! + offset, bytes.count - offset)
                    if count < 0 && errno == EINTR { continue }
                    if count <= 0 { return false }
                    offset += count
                }
                return true
            }
        }
        close(fd)
        if !written { unlink(target.path) }
        return written
    }

    /// A private copy for one yt-dlp run; the caller deletes it afterwards.
    /// yt-dlp writes its cookies back to the file it was given when it exits,
    /// which would undo a `store` or `forget` that happened in the meantime.
    public func lend() -> URL? {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return nil }
        let copy = file.deletingLastPathComponent()
            .appendingPathComponent(stagingPrefix + UUID().uuidString)
        return Self.writePrivately(text, to: copy) ? copy : nil
    }

    /// Delete the cookies and anything a failed `store` or an
    /// unreturned copy left behind.
    public func forget() {
        unlink(file.path)
        let directory = file.deletingLastPathComponent()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name.hasPrefix(stagingPrefix) {
            unlink(directory.appendingPathComponent(name).path)
        }
    }
}
