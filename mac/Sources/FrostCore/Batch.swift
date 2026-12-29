import Foundation

public struct Clip: Identifiable, Equatable {
    public enum Status: Equatable {
        /// `queued` is in the list but not started yet; `waiting` is part of a run.
        case queued, waiting, working(Double), signIn, failed(String), saved
        public var busy: Bool {
            switch self {
            case .waiting, .working: return true
            default: return false
            }
        }
    }
    public let id: String
    public var title: String
    public var status: Status
    public var url: URL { URL(string: "https://www.youtube.com/watch?v=" + id)! }
    // Only validated 11-character YouTube IDs are created by the parser.
    fileprivate init(id: String) {
        self.id = id
        title = "youtu.be/" + id
        status = .waiting
    }
}

public enum Links {
    // Replace this parser with the host parser if playlists or timestamps are required.
    public static func parse(_ source: String) -> [Clip] {
        let pattern = #"(?i)(?<![\w./@-])(?:https?://)?(?:(?:www|m|music)\.)?(?:youtu\.be/|youtube\.com/(?:watch\?(?:[^\s#]*?&)?v=|(?:shorts|live|embed)/))([a-z0-9_-]{11})(?![a-z0-9_-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        var ids = Set<String>()
        return regex.matches(in: source, range: NSRange(source.startIndex..., in: source)).compactMap { match in
            guard let range = Range(match.range(at: 1), in: source) else { return nil }
            let id = String(source[range])
            return ids.insert(id).inserted ? Clip(id: id) : nil
        }
    }
}

public struct Batch: Equatable {
    public private(set) var items: [Clip] = []
    public private(set) var run = UUID()
    public init() {}
    public var busy: Bool { items.contains { $0.status.busy } }
    public var queued: [Clip] { items.filter { $0.status == .queued } }
    public var saved: Int { items.filter { $0.status == .saved }.count }
    public var paused: [Clip] { items.filter { $0.status == .signIn } }
    public var failed: [Clip] {
        items.filter { if case .failed = $0.status { return true }; return false }
    }
    public var unfinished: [Clip] { items.filter { $0.status != .saved } }
    public var complete: Bool { !items.isEmpty && saved == items.count }
    public var progress: Double {
        guard !items.isEmpty else { return 0 }
        let total = items.reduce(0.0) { result, item in
            switch item.status {
            case .working(let p): return result + max(0, min(1, p))
            case .saved: return result + 1
            default: return result
            }
        }
        return total / Double(items.count)
    }

    @discardableResult public mutating func start(_ text: String) -> [Clip] {
        guard !busy else { return [] }
        let clips = Links.parse(text)
        guard !clips.isEmpty else { return [] }
        run = UUID()
        items = clips
        return items
    }

    /// Append the links in `text` that are not in the list yet. While a run is
    /// active they join it and are returned so the caller can dispatch them;
    /// otherwise they sit in the list as `queued` until started.
    @discardableResult public mutating func add(_ text: String) -> [Clip] {
        let known = Set(items.map(\.id))
        var fresh = Links.parse(text).filter { !known.contains($0.id) }
        guard !fresh.isEmpty else { return [] }
        let joining = busy
        if !joining {
            for i in fresh.indices { fresh[i].status = .queued }
        }
        items += fresh
        return joining ? fresh : []
    }

    /// Set a clip's title at any time, whatever its status.
    public mutating func describe(_ id: String, title: String) {
        guard !title.isEmpty, let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].title = title
    }

    /// Take one clip out of the list, unless it is being worked on.
    public mutating func remove(_ id: String) {
        items.removeAll { $0.id == id && !$0.status.busy }
    }

    /// Empty the list. Ignored while a run is active.
    public mutating func clear() {
        guard !busy else { return }
        items = []
        run = UUID()
    }

    // A new token rejects late events from a previous run.
    @discardableResult public mutating func retry(_ subset: [Clip]) -> [Clip] {
        guard !busy else { return [] }
        let ids = Set(subset.map(\.id))
        let indices = items.indices.filter { ids.contains(items[$0].id) && items[$0].status != .saved }
        guard !indices.isEmpty else { return [] }
        run = UUID()
        for i in indices { items[i].status = .waiting }
        return indices.map { items[$0] }
    }

    public mutating func update(_ id: String, run token: UUID, status: Clip.Status, title: String? = nil) {
        guard token == run, let i = items.firstIndex(where: { $0.id == id }),
              items[i].status.busy else { return }
        if let title, !title.isEmpty { items[i].title = title }
        items[i].status = status
    }
    public mutating func cancel() {
        run = UUID()
        for i in items.indices where items[i].status.busy { items[i].status = .failed("Cancelled") }
    }
}
