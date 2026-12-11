import AppKit

/// The app's one in-process MCP server for the video editor, and the
/// editor windows it routes to.
///
/// Each editor window registers its session; a run started from that
/// window's assistant gets `http://127.0.0.1:<port>/mcp/<window id>` with
/// this launch's bearer token, so its tool calls land on that window's live
/// `EditorSession` (on the main actor): edits animate in the timeline and
/// the user can undo them. The server starts the first time a run needs it.
@MainActor final class EditorAgentHub {
    static let shared = EditorAgentHub()

    private var targets: [String: EditorToolTarget] = [:]
    private var server: LoopbackHTTPServer?
    private var starting: Task<UInt16, Error>?
    private(set) var port: UInt16?
    /// Made once per app launch; required on every request.
    let token: String

    init(token: String = LoopbackHTTPServer.makeToken()) {
        self.token = token
    }

    // MARK: Windows

    /// Makes a session's window reachable by the tools (idempotent).
    @discardableResult
    func register(_ session: EditorSession, timeline: NSView? = nil, workspace: URL? = nil) -> EditorToolTarget {
        prune()
        if let existing = target(for: session) {
            if let timeline { existing.timeline = timeline }
            if let workspace { existing.workspace = workspace }
            return existing
        }
        let target = EditorToolTarget(session: session, timeline: timeline, workspace: workspace)
        targets[target.id] = target
        return target
    }

    func target(for session: EditorSession) -> EditorToolTarget? {
        targets.values.first { $0.session === session }
    }

    func target(id: String) -> EditorToolTarget? {
        prune()
        return targets[id]
    }

    /// Windows that have closed drop out.
    private func prune() {
        targets = targets.filter { $0.value.session != nil }
    }

    // MARK: The server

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

    func endpoint(for target: EditorToolTarget) async throws -> URL {
        let port = try await start()
        return URL(string: "http://127.0.0.1:\(port)/mcp/\(target.id)")!
    }

    /// The server as the CLIs launch it: its URL, and the token as an
    /// `Authorization` header (which `MCPLaunch` passes through the
    /// environment, never the command line).
    func resolvedServer(for target: EditorToolTarget) async throws -> MCPResolvedServer {
        let url = try await endpoint(for: target)
        let server = MCPServer(name: EditorAgentTools.displayName, transport: .http, url: url.absoluteString)
        return MCPResolvedServer(server: server, key: AgentWindowTools.windowServerKey,
                                 headers: [(name: "Authorization", value: "Bearer \(token)")], environment: [])
    }

    /// Requests that passed the server's checks: `/mcp/<window id>`, POST only.
    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        let path = request.path.split(separator: "?").first.map(String.init) ?? request.path
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count == 2, parts[0] == "mcp" else { return .text("Not found", status: 404) }
        guard let target = target(id: parts[1]) else {
            return .text("No open editor window with id \(parts[1]); it may have closed", status: 404)
        }
        switch request.method {
        case "POST":
            if let type = request.headers["content-type"], !type.lowercased().hasPrefix("application/json") {
                return .text("Send JSON-RPC as application/json", status: 415)
            }
            guard let reply = await MCPRPC.handle(request.body, provider: target) else { return .empty(202) }
            return .json(reply)
        case "DELETE":
            // No server-side session to end.
            return .empty(200)
        default:
            // No server-initiated stream (GET) in this server.
            return .text("Method not allowed", status: 405, headers: ["Allow": "POST, DELETE"])
        }
    }

    // MARK: The assistant

    /// The tools an editor window lends its assistant runs.
    func windowTools(for session: EditorSession) -> AgentWindowTools {
        let target = register(session)
        return AgentWindowTools(
            serverKey: AgentWindowTools.windowServerKey,
            server: { [weak self, weak target] in
                guard let self, let target else { throw EditError("the editor window has closed") }
                return try await self.resolvedServer(for: target)
            },
            definitions: EditorAgentTools.apiTools,
            call: { [weak target] name, input in
                guard let target else { return .failure("The editor window has closed.", summary: name) }
                let result = await EditorAgentTools.call(name, input, target: target)
                return ToolOutcome(content: result.apiContent, isError: result.isError, summary: result.summary)
            },
            instructions: { backend in Self.instructions(for: backend) })
    }

    /// What the system prompt adds in an editor window.
    static func instructions(for backend: AgentBackend) -> String {
        guard AgentWindowTools.supports(backend) else {
            return """
            You are in Catalog's video editor, but this model can't use the editor's live tools (editor_get, \
            editor_apply…): they're unavailable here. Describe edits for the user to make, or choose Claude or Codex in \
            the model menu to have them made.
            """
        }
        let prefix: String
        switch backend {
        case .claudeCode: prefix = "mcp__\(AgentWindowTools.windowServerKey)__"
        default: prefix = ""
        }
        return """
        You are in Catalog's video editor window, with live tools for the open project (from the \
        \(AgentWindowTools.windowServerKey) server: \(EditorAgentTools.names.map { prefix + $0 }.joined(separator: ", "))).
        - Call editor_get before editing, and again after other changes: it has the ids, frames and handles your commands \
        need. Never guess ids.
        - Make edits with editor_apply: a list of commands applied atomically as one step the user can undo, which animates \
        in their timeline. Name it with actionName. Use "as"/"$label" to refer to clips made earlier in the same list. \
        Prefer this to editing the .cve file by hand: the file is watched and outside edits do apply, but the tools validate \
        every command, explain errors, and keep each change one undoable step.
        - After an edit, check it with editor_view (a frame, or a contact sheet across the changed range): look at cuts, \
        crops, dissolves and fades.
        - Import files with editor_media before placing them. Positions are frames at the project's fps (timecode \
        HH:MM:SS:FF also works where a tool takes a frame).
        - Don't play, seek or export unless the user asks; summarize what you changed in a sentence or two.
        """
    }
}

extension EditorToolTarget: MCPToolProvider {
    var mcpTools: [[String: Any]] { EditorAgentTools.mcpTools }

    var mcpInstructions: String {
        "Live tools for the video project open in a Catalog editor window. Read it with editor_get, change it with editor_apply (one undo step per call), check it with editor_view."
    }

    func callTool(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool) {
        let result = await EditorAgentTools.call(name, arguments, target: self)
        return (result.mcpContent, result.isError)
    }
}
