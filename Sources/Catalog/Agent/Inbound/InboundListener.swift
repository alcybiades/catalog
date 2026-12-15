import Foundation
import Network

/// Where the inbound server listens. Only loopback exists in this build:
/// exposing the server beyond this Mac (LAN, a tunnel, a hosted relay) is a
/// decision the owner hasn't made yet (see docs/mcp-server.md, "Beyond this
/// Mac"). A new case would add its own address, Host/Origin allow-list and
/// transport security here, and nothing else in the server would change.
enum InboundBinding: Equatable, Sendable {
    /// 127.0.0.1 on a fixed port (0 picks a free one, for tests).
    case loopback(port: UInt16)
}

/// The inbound MCP server's HTTP/1.1 listener, on Network framework.
///
/// Before any handler runs it refuses: connections from anywhere but
/// loopback; more than `maxConnections` at once; a `Host` other than this
/// address and port and any `Origin` other than it (DNS rebinding and
/// cross-origin pages); oversized headers or bodies; connections idle for
/// `idleTimeout`. Authentication is the handler's (it knows the tokens).
/// Shares `HTTPParser`, `HTTPRequest` and `HTTPResponse` with the per-run
/// server (`LoopbackHTTPServer`).
final class InboundListener: @unchecked Sendable {
    typealias Handler = @Sendable (HTTPRequest) async -> HTTPResponse

    let binding: InboundBinding
    private let handler: Handler
    private let queue = DispatchQueue(label: "com.grant.catalog.inbound-mcp")
    private var listener: NWListener?
    private var connections: [ObjectIdentifier: NWConnection] = [:]
    private var idleTimers: [ObjectIdentifier: DispatchWorkItem] = [:]
    private let lock = NSLock()
    private var boundPort: UInt16 = 0

    static let maxHeaderBytes = 32 * 1024
    /// Room for a 10 MB file write, JSON-escaped.
    static let maxBodyBytes = 24 * 1024 * 1024
    static let maxConnections = 32
    static let idleTimeout: TimeInterval = 120

    init(binding: InboundBinding, handler: @escaping Handler) {
        self.binding = binding
        self.handler = handler
    }

    var port: UInt16 { lock.lock(); defer { lock.unlock() }; return boundPort }

    func start() async throws -> UInt16 {
        // No endpoint reuse: a second process must not share the port.
        let parameters = NWParameters.tcp
        switch binding {
        case .loopback(let port):
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port) ?? .any)
            parameters.acceptLocalOnly = true
        }
        let listener = try NWListener(using: parameters)
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        return try await withCheckedThrowingContinuation { continuation in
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
                case .failed(let error), .waiting(let error):
                    // `waiting` is how a port already in use shows up.
                    once.done = true
                    listener.cancel()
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
        idleTimers.values.forEach { $0.cancel() }
        idleTimers.removeAll()
        lock.unlock()
        for connection in open { connection.cancel() }
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        guard LoopbackHTTPServer.isLoopback(connection.endpoint) else { connection.cancel(); return }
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
                self.idleTimers.removeValue(forKey: ObjectIdentifier(connection))?.cancel()
                self.lock.unlock()
            default:
                break
            }
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func resetIdleTimer(_ connection: NWConnection) {
        let timer = DispatchWorkItem { [weak connection] in connection?.cancel() }
        lock.lock()
        idleTimers.updateValue(timer, forKey: ObjectIdentifier(connection))?.cancel()
        lock.unlock()
        queue.asyncAfter(deadline: .now() + Self.idleTimeout, execute: timer)
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        resetIdleTimer(connection)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            self.process(buffer, on: connection, closed: isComplete || error != nil)
        }
    }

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

    func respond(to request: HTTPRequest) async -> HTTPResponse {
        if let refusal = check(request) { return refusal }
        return await handler(request)
    }

    /// The Host values this binding answers to.
    var allowedHosts: [String] {
        let port = self.port
        switch binding {
        case .loopback: return ["127.0.0.1:\(port)", "localhost:\(port)"]
        }
    }

    /// Host and Origin, before anything else (so a page probing the port
    /// learns nothing, not even whether a token is right).
    func check(_ request: HTTPRequest) -> HTTPResponse? {
        let hosts = allowedHosts
        guard let host = request.headers["host"]?.lowercased(), hosts.contains(host) else {
            return .text("Forbidden: this server only answers requests addressed to \(hosts[0])", status: 403)
        }
        if let origin = request.headers["origin"]?.lowercased(), !hosts.map({ "http://" + $0 }).contains(origin) {
            return .text("Forbidden: cross-origin requests are refused", status: 403)
        }
        return nil
    }

    static func reason(_ status: Int) -> String {
        switch status {
        case 429: "Too Many Requests"
        case 503: "Service Unavailable"
        default: LoopbackHTTPServer.reason(status)
        }
    }
}
