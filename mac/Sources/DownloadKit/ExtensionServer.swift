import Foundation
import Network

/// A tiny HTTP endpoint on 127.0.0.1 for the browser extension.
///
///   GET  /ping  → is the app running?
///   POST /add   → {"urls": [...], "cookies": "<Netscape cookie file>", "start": true}
///
/// Only the browser extension may call it: the listener accepts loopback
/// connections only, and any request carrying a web page's Origin is refused,
/// so a site open in the browser cannot queue downloads or plant cookies.
public final class ExtensionServer: @unchecked Sendable {
    public static let defaultPort: UInt16 = 47823

    /// The port to listen on: 47823, unless YT2P_PORT names another (for tests).
    public static func port(in environment: [String: String] = ProcessInfo.processInfo.environment) -> UInt16 {
        guard let value = environment["YT2P_PORT"], let port = UInt16(value), port > 0 else {
            return defaultPort
        }
        return port
    }

    public struct Submission: Sendable {
        public let urls: [String]
        public let cookies: String?
        public let start: Bool
    }

    public let port: UInt16
    private let appName: String

    private static let maxRequestBytes = 4 * 1024 * 1024
    private let queue = DispatchQueue(label: "yt2premiere.extension-server")
    private var listener: NWListener?
    private let onSubmit: @MainActor (Submission) -> [String: Any]

    public init(port: UInt16 = ExtensionServer.port(), appName: String = "YT2Premiere",
                onSubmit: @escaping @MainActor (Submission) -> [String: Any]) {
        self.port = port
        self.appName = appName
        self.onSubmit = onSubmit
    }

    /// Start listening. `onFailure` is called (on a background queue, at most
    /// once) if the server is not or no longer reachable, typically because
    /// the port is taken. `onReady` is called once it accepts connections.
    public func start(onReady: @escaping @Sendable () -> Void = {},
                      onFailure: @escaping @Sendable (Error) -> Void) {
        queue.async { [self] in
            let parameters = NWParameters.tcp
            parameters.acceptLocalOnly = true
            // Lets a relaunch listen again at once; a port that another
            // program is listening on still fails.
            parameters.allowLocalEndpointReuse = true
            parameters.requiredLocalEndpoint = .hostPort(
                host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!)

            let listener: NWListener
            do {
                listener = try NWListener(using: parameters)
            } catch {
                onFailure(error)
                return
            }
            // A taken port is not thrown above: it is reported here, later.
            var reported = false
            listener.stateUpdateHandler = { [weak self, weak listener] state in
                switch state {
                case .ready:
                    onReady()
                case .failed(let error), .waiting(let error):
                    guard !reported else { return }
                    reported = true
                    listener?.cancel()
                    self?.listener = nil
                    onFailure(error)
                default:
                    break
                }
            }
            listener.newConnectionHandler = { [weak self] connection in
                guard let self else { return }
                connection.start(queue: self.queue)
                self.read(connection, buffer: Data())
            }
            self.listener = listener
            listener.start(queue: queue)
        }
    }

    public func stop() {
        queue.async { [self] in
            listener?.cancel()
            listener = nil
        }
    }

    // MARK: Reading

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }

            if buffer.count > Self.maxRequestBytes {
                self.respond(connection, status: "413 Payload Too Large", json: ["error": "too large"])
            } else if let length = HTTPRequest.declaredLength(buffer), length > Self.maxRequestBytes {
                self.respond(connection, status: "413 Payload Too Large", json: ["error": "too large"])
            } else if let request = HTTPRequest(buffer) {
                self.route(request, on: connection)
            } else if HTTPRequest.isMalformed(buffer) {
                self.respond(connection, status: "400 Bad Request", json: ["error": "malformed request"])
            } else if done || error != nil {
                connection.cancel()
            } else {
                self.read(connection, buffer: buffer)
            }
        }
    }

    /// A complete HTTP request, or nil while more bytes are still expected.
    struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data

        private static func head(of data: Data) -> (lines: [String], bodyStart: Data.Index)? {
            guard let headerEnd = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            let head = String(decoding: data[data.startIndex..<headerEnd.lowerBound], as: UTF8.self)
            return (head.components(separatedBy: "\r\n"), headerEnd.upperBound)
        }

        private static func headers(_ lines: ArraySlice<String>) -> [String: String] {
            var headers: [String: String] = [:]
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] =
                    line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            return headers
        }

        /// The body size the headers announce, once the headers are complete.
        static func declaredLength(_ data: Data) -> Int? {
            guard let (lines, _) = head(of: data) else { return nil }
            return headers(lines.dropFirst())["content-length"].flatMap { Int($0) }
        }

        /// Complete headers without a usable request line: no further bytes
        /// can turn this into a request.
        static func isMalformed(_ data: Data) -> Bool {
            guard let (lines, _) = head(of: data) else { return false }
            return lines[0].split(separator: " ").count < 2
        }

        init?(_ data: Data) {
            guard let (lines, bodyStart) = Self.head(of: data) else { return nil }
            let requestLine = lines[0].split(separator: " ")
            guard requestLine.count >= 2 else { return nil }

            let headers = Self.headers(lines.dropFirst())
            // A missing, malformed or negative length means "no body".
            let length = max(0, Int(headers["content-length"] ?? "0") ?? 0)
            let received = data[bodyStart...]
            guard received.count >= length else { return nil }

            method = String(requestLine[0])
            path = String(requestLine[1])
            self.headers = headers
            body = Data(received.prefix(length))
        }
    }

    // MARK: Routing

    private func route(_ request: HTTPRequest, on connection: NWConnection) {
        // Browsers attach the page's origin to cross-origin requests. Only an
        // extension's own origin (or none, e.g. curl) is let through.
        if let origin = request.headers["origin"],
           !(origin.hasPrefix("moz-extension://") || origin.hasPrefix("chrome-extension://")) {
            respond(connection, status: "403 Forbidden", json: ["error": "origin not allowed"])
            return
        }
        // A page whose host name was re-pointed at this machine (DNS
        // rebinding) still sends its own name here.
        if let host = request.headers["host"], !Self.isLoopback(host) {
            respond(connection, status: "403 Forbidden", json: ["error": "host not allowed"])
            return
        }

        switch (request.method, request.path) {
        case ("GET", "/ping"):
            respond(connection, status: "200 OK", json: ["ok": true, "app": appName])

        case ("POST", "/add"):
            guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any],
                  let urls = object["urls"] as? [String], !urls.isEmpty else {
                respond(connection, status: "400 Bad Request", json: ["error": "expected {\"urls\": [...]}"])
                return
            }
            let submission = Submission(
                urls: urls,
                cookies: (object["cookies"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                start: object["start"] as? Bool ?? false)
            let onSubmit = onSubmit
            DispatchQueue.main.async {
                let result = MainActor.assumeIsolated { onSubmit(submission) }
                self.queue.async { self.respond(connection, status: "200 OK", json: result) }
            }

        default:
            respond(connection, status: "404 Not Found", json: ["error": "unknown endpoint"])
        }
    }

    /// Whether a Host header names this machine's loopback interface.
    static func isLoopback(_ host: String) -> Bool {
        var name = host.lowercased()
        if name.hasPrefix("[") {
            name = String(name.dropFirst().prefix { $0 != "]" })
        } else if let colon = name.lastIndex(of: ":") {
            name = String(name[..<colon])
        }
        return ["127.0.0.1", "localhost", "::1"].contains(name)
    }

    private func respond(_ connection: NWConnection, status: String, json: [String: Any]) {
        let body = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
        var message = Data(("HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n").utf8)
        message.append(body)
        connection.send(content: message, completion: .contentProcessed { _ in connection.cancel() })
    }
}
