import AppKit

/// The video editor windows the assistant's tools route to, on the app's
/// shared MCP server (`AgentToolServer`).
///
/// Each editor window registers its session; a run started from that
/// window's assistant gets `http://127.0.0.1:<port>/mcp/<window id>` with
/// this launch's bearer token, so its tool calls land on that window's live
/// `EditorSession` (on the main actor): edits animate in the timeline and
/// the user can undo them. The server starts the first time a run needs it.
@MainActor final class EditorAgentHub {
    static let shared = EditorAgentHub(server: .shared)

    private var targets: [String: EditorToolTarget] = [:]
    let server: AgentToolServer
    var port: UInt16? { server.port }
    var token: String { server.token }

    init(server: AgentToolServer) {
        self.server = server
    }

    /// A hub on its own server (tests).
    convenience init(token: String = LoopbackHTTPServer.makeToken()) {
        self.init(server: AgentToolServer(token: token))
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
        server.register(target, id: target.id)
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
        for (id, target) in targets where target.session == nil { server.unregister(id: id) }
        targets = targets.filter { $0.value.session != nil }
    }

    // MARK: The server

    func start() async throws -> UInt16 { try await server.start() }

    func endpoint(for target: EditorToolTarget) async throws -> URL {
        try await server.endpoint(id: target.id)
    }

    /// The server as the CLIs launch it: its URL, and the token as an
    /// `Authorization` header (which `MCPLaunch` passes through the
    /// environment, never the command line).
    func resolvedServer(for target: EditorToolTarget) async throws -> MCPResolvedServer {
        try await server.resolvedServer(id: target.id, key: AgentWindowTools.windowServerKey, name: EditorAgentTools.displayName)
    }

    /// Requests that passed the server's checks: `/mcp/<window id>`, POST only.
    func handle(_ request: HTTPRequest) async -> HTTPResponse {
        prune()
        return await server.handle(request)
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
        - Finishing work Catalog doesn't do (grading, effects, advanced transitions) belongs in DaVinci Resolve or Final \
        Cut Pro: when the user asks, editor_handoff writes the timeline as FCPXML and hands it over; tell them what its \
        report says didn't carry over.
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
