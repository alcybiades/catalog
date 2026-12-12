import Foundation
import Network
import Security

/// One HTTP request, as the server hands it to its handler.
struct HTTPRequest: Sendable {
    var method: String
    var path: String
    /// Header names lowercased.
    var headers: [String: String]
    var body: Data
}

struct HTTPResponse: Sendable {
    var status: Int
    var contentType: String?
    var headers: [String: String] = [:]
    var body: Data = Data()

    static func json(_ data: Data, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, contentType: "application/json", body: data)
    }

    static func text(_ message: String, status: Int, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(status: status, contentType: "text/plain; charset=utf-8", headers: headers, body: Data(message.utf8))
    }

    static func empty(_ status: Int) -> HTTPResponse { HTTPResponse(status: status, contentType: nil) }
}

/// A small HTTP/1.1 server for Catalog's in-app MCP endpoint, on Network
/// framework with no other dependencies.
///
/// It listens on 127.0.0.1 only (an ephemeral port) and refuses, before any
/// handler runs: connections from anywhere but loopback; requests without
/// `Authorization: Bearer <token>` (the token is made per app launch and
/// compared in constant time); a `Host` other than this loopback address
/// and port, and any `Origin` other than it (so a web page can't reach the
/// server through DNS rebinding or a cross-origin request); oversized
/// headers or bodies.
final class LoopbackHTTPServer: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    let token: String
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.grant.catalog.agent-tools")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private let lock = NSLock()
    private var boundPort: UInt16 = 0

    static let maxHeaderBytes = 32 * 1024
    static let maxBodyBytes = 16 * 1024 * 1024
    static let maxConnections = 64

    init(token: String = LoopbackHTTPServer.makeToken(), handler: @escaping Handler) {
        self.token = token
        self.handler = handler
    }

    var port: UInt16 { lock.lock(); defer { lock.unlock() }; return boundPort }

    /// 32 random bytes as hex.
    static func makeToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) != errSecSuccess {
            bytes = (0..<32).map { _ in UInt8.random(in: 0...255) }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Starts listening on 127.0.0.1 and returns the port.
    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        parameters.acceptLocalOnly = true
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        return try await withCheckedThrowingContinuation { continuation in
            // State updates arrive on `queue`, one at a time.
            final class Once: @unchecked Sendable { var done = false }
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                guard !once.done else { return }
                switch state {
                case .ready:
                    once.done = true
                    let port = listener.port?.rawValue ?? 0
                    if let self { self.lock.lock(); self.boundPort = port; self.lock.unlock() }
                    continuation.resume(returning: port)
                case .failed(let error):
                    once.done = true
                    continuation.resume(throwing: error)
                case .cancelled:
                    once.done = true
                    continuation.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        lock.lock()
        let open = connections.values
        connections.removeAll()
        lock.unlock()
        for connection in open { connection.cancel() }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard Self.isLoopback(connection.endpoint) else { connection.cancel(); return }
        lock.lock()
        let full = connections.count >= Self.maxConnections
        if !full { connections[ObjectIdentifier(connection)] = connection }
        lock.unlock()
        guard !full else { connection.cancel(); return }
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            switch state {
            case .failed, .cancelled:
                guard let self, let connection else { return }
                self.lock.lock()
                self.connections[ObjectIdentifier(connection)] = nil
                self.lock.unlock()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            self.process(buffer, on: connection, closed: isComplete || error != nil)
        }
    }

    /// Answers the request at the front of `buffer`, then the next one
    /// (pipelined or kept alive), receiving more bytes when it runs out.
    private func process(_ buffer: Data, on connection: NWConnection, closed: Bool) {
        switch HTTPParser.parse(buffer, maxHeader: Self.maxHeaderBytes, maxBody: Self.maxBodyBytes) {
        case .incomplete:
            if closed { connection.cancel(); return }
            receive(on: connection, buffer: buffer)
        case .invalid(let status, let message):
            send(.text(message, status: status), on: connection, keepAlive: false, then: nil)
        case .request(let request, let rest):
            let keepAlive = request.headers["connection"]?.lowercased() != "close" && !closed
            Task {
                let response = await self.respond(to: request)
                self.send(response, on: connection, keepAlive: keepAlive) {
                    self.process(rest, on: connection, closed: false)
                }
            }
        }
    }

    private func send(_ response: HTTPResponse, on connection: NWConnection, keepAlive: Bool, then next: (() -> Void)?) {
        var head = "HTTP/1.1 \(response.status) \(Self.reason(response.status))\r\n"
        if let type = response.contentType { head += "Content-Type: \(type)\r\n" }
        for (name, value) in response.headers.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        head += "Content-Length: \(response.body.count)\r\n"
        head += "Cache-Control: no-store\r\n"
        head += keepAlive ? "Connection: keep-alive\r\n\r\n" : "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        data.append(response.body)
        connection.send(content: data, completion: .contentProcessed { error in
            if keepAlive, error == nil, let next { next() } else { connection.cancel() }
        })
    }

    // MARK: Checks

    /// The request, after the security checks.
    func respond(to request: HTTPRequest) async -> HTTPResponse {
        if let refusal = check(request) { return refusal }
        return await handler(request)
    }

    /// Why a request is refused, or nil. Host and Origin come first, so a
    /// browser page probing the port learns nothing about the token.
    func check(_ request: HTTPRequest) -> HTTPResponse? {
        let port = self.port
        let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = request.headers["host"]?.lowercased(), hosts.contains(host) else {
            return .text("Forbidden: this server only answers requests addressed to 127.0.0.1:\(port)", status: 403)
        }
        if let origin = request.headers["origin"]?.lowercased(), !hosts.map({ "http://" + $0 }).contains(origin) {
            return .text("Forbidden: cross-origin requests are refused", status: 403)
        }
        guard let authorization = request.headers["authorization"],
              let space = authorization.firstIndex(of: " "),
              authorization[..<space].lowercased() == "bearer",
              Self.constantTimeEqual(String(authorization[authorization.index(after: space)...]).trimmingCharacters(in: .whitespaces), token) else {
            return .text("Unauthorized: a bearer token is required", status: 401)
        }
        return nil
    }

    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var difference: UInt8 = 0
        for index in x.indices { difference |= x[index] ^ y[index] }
        return difference == 0
    }

    static func isLoopback(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let address): return address.isLoopback
        case .ipv6(let address): return address.isLoopback || address == IPv6Address("::ffff:127.0.0.1")
        case .name(let name, _): return name == "localhost" || name == "127.0.0.1"
        @unknown default: return false
        }
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 411: "Length Required"
        case 413: "Payload Too Large"
        case 415: "Unsupported Media Type"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        default: "Status"
        }
    }
}

/// HTTP/1.1 request framing: a request line, headers, and a body sized by
/// `Content-Length` or sent chunked.
enum HTTPParser {
    enum Result {
        case incomplete
        case invalid(status: Int, message: String)
        /// A whole request, and the bytes after it (a pipelined next request).
        case request(HTTPRequest, rest: Data)
    }

    static func parse(_ buffer: Data, maxHeader: Int, maxBody: Int) -> Result {
        let separator = Data("\r\n\r\n".utf8)
        guard let end = buffer.range(of: separator) else {
            return buffer.count > maxHeader ? .invalid(status: 431, message: "Headers too large") : .incomplete
        }
        guard end.lowerBound - buffer.startIndex <= maxHeader,
              let head = String(data: buffer[buffer.startIndex..<end.lowerBound], encoding: .utf8) else {
            return .invalid(status: 431, message: "Headers too large or not UTF-8")
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ")
        guard requestLine.count == 3, requestLine[2].hasPrefix("HTTP/1.") else { return .invalid(status: 400, message: "Bad request line") }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(status: 400, message: "Bad header") }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            headers[name] = headers[name].map { $0 + ", " + value } ?? value
        }
        let bodyStart = end.upperBound
        var body = Data()
        var next = bodyStart
        if headers["transfer-encoding"]?.lowercased().contains("chunked") == true {
            switch dechunk(buffer, from: bodyStart, maxBody: maxBody) {
            case .incomplete: return .incomplete
            case .invalid(let status, let message): return .invalid(status: status, message: message)
            case .done(let data, let after): body = data; next = after
            }
        } else if let length = headers["content-length"] {
            guard let count = Int(length), count >= 0 else { return .invalid(status: 400, message: "Bad Content-Length") }
            guard count <= maxBody else { return .invalid(status: 413, message: "Body too large") }
            guard buffer.endIndex - bodyStart >= count else { return .incomplete }
            body = buffer[bodyStart..<bodyStart + count]
            next = bodyStart + count
        }
        let request = HTTPRequest(method: String(requestLine[0]).uppercased(), path: String(requestLine[1]), headers: headers, body: Data(body))
        return .request(request, rest: Data(buffer[next...]))
    }

    private enum Chunked { case incomplete, invalid(Int, String), done(Data, Int) }

    private static func dechunk(_ buffer: Data, from start: Int, maxBody: Int) -> Chunked {
        var body = Data()
        var index = start
        let crlf = Data("\r\n".utf8)
        while true {
            guard let lineEnd = buffer.range(of: crlf, in: index..<buffer.endIndex) else { return .incomplete }
            let sizeText = String(decoding: buffer[index..<lineEnd.lowerBound], as: UTF8.self).split(separator: ";").first ?? ""
            guard let size = Int(sizeText.trimmingCharacters(in: .whitespaces), radix: 16), size >= 0 else { return .invalid(400, "Bad chunk size") }
            index = lineEnd.upperBound
            if size == 0 {
                // Trailers (if any) end with an empty line.
                guard let trailerEnd = buffer.range(of: crlf, in: index..<buffer.endIndex) else { return .incomplete }
                if trailerEnd.lowerBound == index { return .done(body, trailerEnd.upperBound) }
                guard let end = buffer.range(of: Data("\r\n\r\n".utf8), in: index..<buffer.endIndex) else { return .incomplete }
                return .done(body, end.upperBound)
            }
            guard body.count + size <= maxBody else { return .invalid(413, "Body too large") }
            guard buffer.endIndex - index >= size + 2 else { return .incomplete }
            body.append(buffer[index..<index + size])
            index += size + 2
        }
    }
}
