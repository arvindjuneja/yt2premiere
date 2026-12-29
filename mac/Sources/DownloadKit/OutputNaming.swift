import Foundation

/// File names for finished downloads.
///
/// yt-dlp writes every video as "Title [id].ext", so two videos that share a
/// title can never resume, skip or overwrite each other's files. A finished
/// file is then renamed to plain "Title.ext" when that name is free, and
/// marked with the video's ID, which is how a later request for the same video
/// finds it again whatever it is called.
public enum OutputNaming {
    /// The title is cut to 180 bytes: long titles in multi-byte scripts would
    /// otherwise exceed the 255-byte file name limit.
    public static let template = "%(title).180B [%(id)s].%(ext)s"

    /// Audio is extracted under a name of its own. yt-dlp writes the MP3
    /// straight to its final name, so one that was interrupted looks finished
    /// to the next run; this name tells such leftovers from real files. It
    /// also keeps yt-dlp's source file, which it deletes afterwards, apart
    /// from the finished video.
    public static let audioTemplate = "%(title).180B [%(id)s]\(audioMark).%(ext)s"
    static let audioMark = ".audio"

    static let attribute = "io.github.arvindjuneja.yt2premiere.video-id"

    /// The video ID a finished download was marked with.
    public static func tag(of file: URL) -> String? {
        var buffer = [UInt8](repeating: 0, count: 64)
        let count = getxattr(file.path, attribute, &buffer, buffer.count, 0, 0)
        guard count > 0 else { return nil }
        return String(decoding: buffer[0..<count], as: UTF8.self)
    }

    static func setTag(_ id: String, on file: URL) {
        let bytes = Array(id.utf8)
        setxattr(file.path, attribute, bytes, bytes.count, 0, 0)
    }

    /// A finished download of this video in `folder`, if there is one.
    public static func existing(id: String, ext: String, in folder: URL) -> URL? {
        let files = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
        return files.first {
            $0.pathExtension.caseInsensitiveCompare(ext) == .orderedSame && tag(of: $0) == id
        }
    }

    /// "Title [id].ext" or "Title [id].audio.ext" → "Title.ext".
    static func clean(_ file: URL, id: String) -> URL? {
        strip(" [\(id)]", from: strip(audioMark, from: file) ?? file)
    }

    private static func strip(_ suffix: String, from file: URL) -> URL? {
        let stem = file.deletingPathExtension().lastPathComponent
        guard stem.hasSuffix(suffix), stem.count > suffix.count else { return nil }
        return file.deletingLastPathComponent()
            .appendingPathComponent(String(stem.dropLast(suffix.count)))
            .appendingPathExtension(file.pathExtension)
    }

    /// Give a finished download its final name and mark it. `id` is the ID in
    /// the file name; `tag` is the ID the file is found by later. Returns
    /// where the file ended up: the plain name, or the one with the ID when
    /// the plain name belongs to another file.
    @discardableResult
    public static func settle(_ file: URL, id: String, tag: String) -> URL {
        let names = [clean(file, id: id), strip(audioMark, from: file)].compactMap { $0 }
        let final = names.first { move(file, to: $0) } ?? file
        setTag(tag, on: final)
        return final
    }

    /// Fails instead of replacing when something is already there.
    private static func move(_ file: URL, to name: URL) -> Bool {
        if renamex_np(file.path, name.path, UInt32(RENAME_EXCL)) == 0 { return true }
        // A volume without exclusive renames.
        return errno == ENOTSUP && !FileManager.default.fileExists(atPath: name.path)
            && rename(file.path, name.path) == 0
    }
}
