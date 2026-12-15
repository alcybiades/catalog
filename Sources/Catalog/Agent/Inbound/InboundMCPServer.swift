import Foundation
import Network
import Observation

/// Catalog's inbound MCP server: lets agents outside the app (Claude Code,
/// Codex, any MCP client) browse and change the folders a connection was
/// granted. Off by default; on, it listens on 127.0.0.1 at a fixed port
/// (Settings → connected agents). Separate from `AgentToolServer`, the
/// per-run server Catalog's own assistant uses. See docs/mcp-server.md.
@MainActor @Observable final class InboundMCPServer {
    static let shared = InboundMCPServer(store: .shared)

    enum Status: Equatable {
        case off
        case starting
        case listening(port: Int)
        case failed(String)
    }

    private(set) var status: Status = .off
    let store: InboundStore
    @ObservationIgnored private var listener: InboundListener?
    @ObservationIgnored private var badTokens: [Date] = []
    @ObservationIgnored private var applying = false
    @ObservationIgnored private var reapply = false

    /// More wrong tokens than this in `badTokenWindow` get 429 until it passes.
    static let badTokenLimit = 10
    static let badTokenWindow: TimeInterval = 60
    static let endpointPath = "/mcp"

    init(store: InboundStore) {
        self.store = store
    }

    var port: Int? {
        if case .listening(let port) = status { return port }
        return nil
    }

    var endpoint: String { "http://127.0.0.1:\(port ?? store.port)\(Self.endpointPath)" }

    /// Starts, stops or moves the listener to match the store.
    func apply() async {
        if applying { reapply = true; return }
        applying = true
        defer { applying = false }
        repeat {
            reapply = false
            let wanted: InboundBinding? = store.enabled ? .loopback(port: UInt16(clamping: store.port)) : nil
            if let listener, wanted == listener.binding, case .listening = status { continue }
            listener?.stop()
            listener = nil
            guard let wanted else { status = .off; continue }
            status = .starting
            let listener = InboundListener(binding: wanted) { [weak self] request in
                guard let self else { return .text("Gone", status: 503) }
                return await self.handle(request)
            }
            do {
                let port = try await listener.start()
                self.listener = listener
                status = .listening(port: Int(port))
            } catch {
                listener.stop()
                status = .failed(Self.describe(error, port: store.port))
            }
        } while reapply
    }

    func stop() {
        listener?.stop()
        listener = nil
        status = .off
    }

    static func describe(_ error: Error, port: Int) -> String {
        if case .posix(let code) = error as? NWError, code == .EADDRINUSE {
            return "Port \(port) is in use by another app; pick another port."
        }
        return "Couldn’t listen on port \(port): \(error.localizedDescription)"
    }

    // MARK: Requests

    /// After the listener's Host/Origin checks: the endpoint, the token, then MCP.
    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let path = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path
        guard path == Self.endpointPath || path == Self.endpointPath + "/" else {
            return .text("Not found: the MCP endpoint is \(Self.endpointPath)", status: 404)
        }
        guard let connection = authenticate(request) else {
            store.refusedRequests += 1
            let now = Date()
            badTokens = badTokens.filter { now.timeIntervalSince($0) < Self.badTokenWindow } + [now]
            // Slow down guessing (pointless against 256-bit tokens, but it
            // keeps a misbehaving client from spinning).
            try? await Task.sleep(for: .milliseconds(200))
            if badTokens.count > Self.badTokenLimit {
                return .text("Too many requests with a wrong token; try again in a minute.", status: 429,
                             headers: ["Retry-After": "\(Int(Self.badTokenWindow))"])
            }
            return .text("Unauthorized: send Authorization: Bearer <token> with a token from Catalog's Settings → connected agents.",
                         status: 401, headers: ["WWW-Authenticate": "Bearer realm=\"catalog\""])
        }
        switch request.method {
        case "POST":
            break
        default:
            // No standalone SSE stream and no sessions to end.
            return .text("Method not allowed", status: 405, headers: ["Allow": "POST"])
        }
        if let type = request.headers["content-type"], !type.lowercased().hasPrefix("application/json") {
            return .text("Send JSON-RPC as application/json", status: 415)
        }
        let tools = InboundTools(connectionID: connection.id, name: connection.name, grants: connection.grants)
        let store = self.store
        tools.log = { tool, path, ok, note in store.record(connection.id, tool: tool, path: path, ok: ok, note: note) }
        let reply = await InboundRPC.handle(request.body, headers: request.headers, tools: tools)
        store.touch(connection.id, client: reply.client)
        return reply.http
    }

    private func authenticate(_ request: HTTPRequest) -> InboundStore.Connection? {
        guard let authorization = request.headers["authorization"], let space = authorization.firstIndex(of: " "),
              authorization[..<space].lowercased() == "bearer" else { return nil }
        let token = authorization[authorization.index(after: space)...].trimmingCharacters(in: .whitespaces)
        return store.authenticate(token)
    }

    // MARK: Snippets

    /// Ready-to-paste configurations for a token.
    struct Snippets {
        var claudeCode: String
        var mcpJSON: String
        var codex: String
    }

    static func snippets(endpoint: String, token: String, key: String = "catalog") -> Snippets {
        let claude = "claude mcp add --transport http \(key) \(endpoint) --header \"Authorization: Bearer \(token)\""
        let json = """
        {
          "mcpServers": {
            "\(key)": {
              "type": "http",
              "url": "\(endpoint)",
              "headers": { "Authorization": "Bearer \(token)" }
            }
          }
        }
        """
        let codex = """
        export CATALOG_MCP_TOKEN=\(token)
        codex mcp add \(key) --url \(endpoint) --bearer-token-env-var CATALOG_MCP_TOKEN
        """
        return Snippets(claudeCode: claude, mcpJSON: json, codex: codex)
    }

    // MARK: Launch

    /// Flags whose next argument is a value (see `AppDelegate.valueFlags`).
    static let valueFlags: Set<String> = Set(["--inbound-mcp-fixture", "--inbound-mcp-info"]).union(ConnectedAgentsWindow.valueFlags)

    /// At launch: the server follows the store from now on; in test mode,
    /// `--inbound-mcp-fixture file.json` seeds connections (with known
    /// tokens, turning the server on) and `--inbound-mcp-info file` writes
    /// `{"url", "port"}` once it listens.
    static func launch(args: [String]) {
        let server = shared
        func value(_ flag: String) -> String? {
            args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? args[$0 + 1] : nil }
        }
        if AppState.isTesting, let fixture = value("--inbound-mcp-fixture") {
            do { try server.store.loadFixture(URL(fileURLWithPath: fixture)) } catch {
                NSLog("inbound MCP fixture: \(error.localizedDescription)")
            }
        }
        server.store.onServerSettingsChange = { [weak server] in Task { await server?.apply() } }
        Task {
            await server.apply()
            if AppState.isTesting, let info = value("--inbound-mcp-info") {
                var json: [String: Any] = ["status": "\(server.status)"]
                if let port = server.port { json["port"] = port; json["url"] = server.endpoint }
                if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .withoutEscapingSlashes]) {
                    try? data.write(to: URL(fileURLWithPath: info), options: .atomic)
                }
            }
            ConnectedAgentsWindow.runScripting(args: args)
        }
    }
}
