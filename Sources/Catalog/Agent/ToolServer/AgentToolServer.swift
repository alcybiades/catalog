import Foundation

/// The app's one in-process MCP server: tools windows lend their assistant
/// runs (the video editor's, a note window's tables), each at its own path.
///
/// A provider registers under an id and is reachable at
/// `http://127.0.0.1:<port>/mcp/<id>` with this launch's bearer token (see
/// `LoopbackHTTPServer` for the checks every request passes). Providers are
/// held weakly: a closed window's path answers 404. The server starts the
/// first time a run needs it.
@MainActor final class AgentToolServer {
    static let shared = AgentToolServer()

    private struct Entry { weak var provider: MCPToolProvider? }
    private var providers: [String: Entry] = [:]
    private var server: LoopbackHTTPServer?
    private var starting: Task<UInt16, Error>?
    private(set) var port: UInt16?
    /// Made once per app launch; required on every request.
    let token: String

    init(token: String = LoopbackHTTPServer.makeToken()) {
        self.token = token
    }

    func register(_ provider: MCPToolProvider, id: String) {
        prune()
        providers[id] = Entry(provider: provider)
    }

    func unregister(id: String) { providers[id] = nil }

    func provider(id: String) -> MCPToolProvider? {
        prune()
        return providers[id]?.provider
    }

    private func prune() { providers = providers.filter { $0.value.provider != nil } }

    /// Starts the server (once) and returns its port.
    func start() async throws -> UInt16 {
        if let port { return port }
        if let starting { return try await starting.value }
        let server = LoopbackHTTPServer(token: token) { [weak self] request in
            guard let self else { return .text("Gone", status: 503) }
            return await self.handle(request)
        }
        self.server = server
        let task = Task { try await server.start() }
        starting = task
        do {
            let port = try await task.value
            self.port = port
            starting = nil
            return port
        } catch {
            starting = nil
            self.server = nil
            throw error
        }
    }

    func endpoint(id: String) async throws -> URL {
        let port = try await start()
        return URL(string: "http://127.0.0.1:\(port)/mcp/\(id)")!
    }

    /// A provider as the CLIs launch it: its URL under `key`, and the token
    /// as an `Authorization` header (which `MCPLaunch` passes through the
    /// environment, never the command line).
    func resolvedServer(id: String, key: String, name: String) async throws -> MCPResolvedServer {
        let url = try await endpoint(id: id)
        let server = MCPServer(name: name, transport: .http, url: url.absoluteString)
        return MCPResolvedServer(server: server, key: key, headers: [(name: "Authorization", value: "Bearer \(token)")], environment: [])
    }

    /// Requests that passed the server's checks: `/mcp/<id>`, POST only.
    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "mcp" else { return .text("Not found", status: 404) }
        guard let provider = provider(id: parts[1]) else {
            return .text("No open window with id \(parts[1]); it may have closed", status: 404)
        }
        switch request.method {
        case "POST":
            if let type = request.headers["content-type"], !type.lowercased().hasPrefix("application/json") {
                return .text("Send JSON-RPC as application/json", status: 415)
            }
            guard let reply = await MCPRPC.handle(request.body, provider: provider) else { return .empty(202) }
            return .json(reply)
        case "DELETE":
            // No server-side session to end.
            return .empty(200)
        default:
            // No server-initiated stream (GET) in this server.
            return .text("Method not allowed", status: 405, headers: ["Allow": "POST, DELETE"])
        }
    }
}
