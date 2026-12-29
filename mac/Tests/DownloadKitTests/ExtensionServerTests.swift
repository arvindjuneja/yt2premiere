import XCTest
@testable import DownloadKit

final class ExtensionServerTests: XCTestCase {
    func testPortOverride() {
        XCTAssertEqual(ExtensionServer.port(in: [:]), 47823)
        XCTAssertEqual(ExtensionServer.port(in: ["YT2P_PORT": "50123"]), 50123)
        XCTAssertEqual(ExtensionServer.port(in: ["YT2P_PORT": "nonsense"]), 47823)
        XCTAssertEqual(ExtensionServer.port(in: ["YT2P_PORT": "0"]), 47823)
        XCTAssertEqual(ExtensionServer.port(in: ["YT2P_PORT": "70000"]), 47823)
    }

    func testLoopbackHosts() {
        XCTAssertTrue(ExtensionServer.isLoopback("127.0.0.1:47823"))
        XCTAssertTrue(ExtensionServer.isLoopback("localhost"))
        XCTAssertTrue(ExtensionServer.isLoopback("LOCALHOST:1"))
        XCTAssertTrue(ExtensionServer.isLoopback("[::1]:47823"))
        XCTAssertFalse(ExtensionServer.isLoopback("evil.example:47823"))
        XCTAssertFalse(ExtensionServer.isLoopback("127.0.0.1.evil.example"))
    }

    /// A request may arrive cut at any byte, even inside a character.
    func testRequestSplitAnywhere() {
        let body = Data(#"{"urls": ["zażółć"]}"#.utf8)
        let whole = Data("POST /add HTTP/1.1\r\nHost: localhost\r\ncontent-length: \(body.count)\r\n\r\n".utf8) + body
        for cut in 0..<whole.count {
            XCTAssertNil(ExtensionServer.HTTPRequest(whole.prefix(cut)), "cut at \(cut)")
            XCTAssertFalse(ExtensionServer.HTTPRequest.isMalformed(whole.prefix(cut)))
        }
        let request = ExtensionServer.HTTPRequest(whole + Data("extra".utf8))
        XCTAssertEqual(request?.path, "/add")
        XCTAssertEqual(request?.body, body)
    }

    // MARK: Over the wire

    /// A port nothing listens on (found by binding port 0 and letting go).
    private func freePort() throws -> UInt16 {
        let fd = try boundSocket(port: 0, listen: false)
        defer { close(fd) }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    private func boundSocket(port: UInt16, listen listening: Bool) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, !listening || listen(fd, 4) == 0 else {
            close(fd)
            throw POSIXError(.init(rawValue: errno) ?? .EADDRINUSE)
        }
        return fd
    }

    private func startServer(port: UInt16, onSubmit: @escaping @MainActor (ExtensionServer.Submission) -> [String: Any]
                                = { _ in ["ok": true] }) async throws -> ExtensionServer {
        let server = ExtensionServer(port: port, appName: "Test", onSubmit: onSubmit)
        let ready = expectation(description: "listening")
        server.start(onReady: { ready.fulfill() }, onFailure: { XCTFail("server failed: \($0)") })
        await fulfillment(of: [ready], timeout: 5)
        addTeardownBlock { server.stop() }
        return server
    }

    private func call(_ port: UInt16, _ method: String, _ path: String, body: String? = nil,
                      headers: [String: String] = [:]) async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        request.httpBody = body.map { Data($0.utf8) }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let session = URLSession(configuration: .ephemeral)
        let (data, response) = try await session.data(for: request)
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] ?? [:]
        return ((response as! HTTPURLResponse).statusCode, json)
    }

    /// Send bytes exactly as given; returns the status line.
    private func raw(_ port: UInt16, _ text: String) throws -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { throw POSIXError(.init(rawValue: errno) ?? .ECONNREFUSED) }
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = text.withCString { send(fd, $0, strlen($0), 0) }
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = recv(fd, &buffer, buffer.count, 0)
        let reply = String(decoding: buffer[0..<max(count, 0)], as: UTF8.self)
        return reply.components(separatedBy: "\r\n").first ?? ""
    }

    func testPingAndAdd() async throws {
        let port = try freePort()
        let received = Received()
        _ = try await startServer(port: port) { submission in
            received.submissions.append(submission)
            return ["ok": true, "added": submission.urls.count, "total": 5, "downloading": false,
                    "cookies": submission.cookies != nil]
        }

        let (status, ping) = try await call(port, "GET", "/ping")
        XCTAssertEqual(status, 200)
        XCTAssertEqual(ping["ok"] as? Bool, true)
        XCTAssertEqual(ping["app"] as? String, "Test")

        let body = ##"{"urls": ["https://youtu.be/aaaaaaaaaaa", "https://youtu.be/bbbbbbbbbbb"], "cookies": "# dummy", "start": true}"##
        let (added, reply) = try await call(port, "POST", "/add", body: body,
                                            headers: ["Origin": "moz-extension://1234"])
        XCTAssertEqual(added, 200)
        XCTAssertEqual(reply["added"] as? Int, 2)
        XCTAssertEqual(reply["cookies"] as? Bool, true)
        let submissions = await MainActor.run { received.submissions }
        XCTAssertEqual(submissions.count, 1)
        XCTAssertEqual(submissions.first?.urls.count, 2)
        XCTAssertEqual(submissions.first?.cookies, "# dummy")
        XCTAssertEqual(submissions.first?.start, true)

        // Optional fields left out; an empty cookie text counts as none.
        let (_, plain) = try await call(port, "POST", "/add", body: #"{"urls": ["x"], "cookies": ""}"#,
                                        headers: ["Origin": "chrome-extension://abcd"])
        XCTAssertEqual(plain["cookies"] as? Bool, false)
        let last = await MainActor.run { received.submissions.last }
        XCTAssertEqual(last?.start, false)
        XCTAssertNil(last?.cookies)
    }

    func testRefusals() async throws {
        let port = try freePort()
        let received = Received()
        _ = try await startServer(port: port) { submission in
            received.submissions.append(submission)
            return ["ok": true]
        }
        let body = #"{"urls": ["https://youtu.be/aaaaaaaaaaa"], "cookies": "planted"}"#

        // A web page, a sandboxed frame, a re-pointed host name.
        for origin in ["https://evil.example", "null", "http://127.0.0.1:47823"] {
            let (status, reply) = try await call(port, "POST", "/add", body: body, headers: ["Origin": origin])
            XCTAssertEqual(status, 403, origin)
            XCTAssertNotNil(reply["error"] as? String)
        }
        let (pingStatus, _) = try await call(port, "GET", "/ping", headers: ["Origin": "https://evil.example"])
        XCTAssertEqual(pingStatus, 403)
        XCTAssertTrue(try raw(port, "POST /add HTTP/1.1\r\nHost: evil.example:\(port)\r\nContent-Length: 2\r\n\r\n{}")
            .contains("403"))

        for bad in ["not json", "{}", #"{"urls": []}"#, #"{"urls": "https://youtu.be/aaaaaaaaaaa"}"#, #"{"urls": [1, 2]}"#] {
            let (status, reply) = try await call(port, "POST", "/add", body: bad)
            XCTAssertEqual(status, 400, bad)
            XCTAssertNotNil(reply["error"] as? String)
        }
        let (missing, _) = try await call(port, "GET", "/nothing")
        XCTAssertEqual(missing, 404)
        let (wrongMethod, _) = try await call(port, "GET", "/add")
        XCTAssertEqual(wrongMethod, 404)

        // Malformed sizes must not crash or hang the server.
        XCTAssertTrue(try raw(port, "POST /add HTTP/1.1\r\nContent-Length: -5\r\n\r\n").contains("400"))
        XCTAssertTrue(try raw(port, "POST /add HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n").contains("413"))
        XCTAssertTrue(try raw(port, "POST /add HTTP/1.1\r\nContent-Length: 99999999999999999999999\r\n\r\n").contains("400"))
        XCTAssertTrue(try raw(port, "POST /add HTTP/1.1\r\nContent-Length: \(Int.max)\r\n\r\n").contains("413"))
        XCTAssertTrue(try raw(port, "nonsense\r\n\r\n").contains("400"))
        XCTAssertTrue(try raw(port, "\r\n\r\n").contains("400"))
        let (alive, _) = try await call(port, "GET", "/ping")
        XCTAssertEqual(alive, 200)

        let count = await MainActor.run { received.submissions.count }
        XCTAssertEqual(count, 0, "a refused request reached the app")
    }

    /// The port is taken by something else (e.g. the other YT → Premiere app):
    /// NWListener does not throw, the failure arrives later.
    func testTakenPortIsReported() async throws {
        let fd = try boundSocket(port: 0, listen: true)
        defer { close(fd) }
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        let port = UInt16(bigEndian: address.sin_port)

        let failed = expectation(description: "failure reported")
        let server = ExtensionServer(port: port) { _ in [:] }
        server.start(onReady: { XCTFail("listening on a taken port") }, onFailure: { _ in failed.fulfill() })
        await fulfillment(of: [failed], timeout: 5)
    }

    func testSecondServerOnSamePortIsReported() async throws {
        let port = try freePort()
        _ = try await startServer(port: port)
        let failed = expectation(description: "failure reported")
        let second = ExtensionServer(port: port) { _ in [:] }
        second.start(onReady: { XCTFail("two servers on one port") }, onFailure: { _ in failed.fulfill() })
        await fulfillment(of: [failed], timeout: 5)

        // The first one is unharmed.
        let (status, _) = try await call(port, "GET", "/ping")
        XCTAssertEqual(status, 200)
    }
}

@MainActor
private final class Received: Sendable {
    var submissions: [ExtensionServer.Submission] = []
    nonisolated init() {}
}
