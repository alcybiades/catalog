import Foundation

/// Tools a window lends to the assistant runs started from it: the video
/// editor's live editing tools, or a note window's table tools. Carried by the window's `AgentContext`, so
/// a run started from any other window (a note, an article) never has them.
///
/// The CLIs (Claude Code, Codex) reach them as an MCP server Catalog runs
/// on localhost; the Messages API loop calls them in-process with the same
/// definitions. Apple Intelligence can't use tools.
struct AgentWindowTools {
    /// The key the CLIs know the server by: tools are `mcp__<key>__<tool>`.
    let serverKey: String
    /// Starts the in-app server if needed and says how to reach it, with
    /// the bearer token as a header (passed through the environment).
    let server: @MainActor () async throws -> MCPResolvedServer
    /// Tool definitions (`name`, `description`, `input_schema`) for the Messages API.
    let definitions: [[String: Any]]
    /// Runs one tool in-process (the Messages API loop).
    let call: @MainActor (_ name: String, _ input: [String: Any]) async -> ToolOutcome
    /// What the system prompt says about the tools for a backend, including
    /// that they're unavailable when the backend can't take them.
    let instructions: @MainActor (AgentBackend) -> String

    /// Whether `backend` gets the tools at all.
    static func supports(_ backend: AgentBackend) -> Bool {
        switch backend {
        case .claudeCode, .codex, .claudeAPI: true
        case .apple: false
        }
    }

    /// Tool-result content from these tools that the transcript shows: only
    /// pictures (a viewed frame), not paths that happen to be in JSON text.
    static func transcriptContent(_ content: Any?) -> Any? {
        guard let blocks = content as? [[String: Any]] else { return nil }
        return blocks.filter { $0["type"] as? String == "image" }
    }

    /// Whether an MCP server key is a window's (the editor's or a note window's).
    static func isWindowTool(server: String) -> Bool { server == windowServerKey || server == NoteTableTools.serverKey }

    /// Whether a Claude Code tool name (`mcp__<key>__…`) is a window tool.
    static func isWindowTool(name: String) -> Bool {
        [windowServerKey, NoteTableTools.serverKey].contains { name.hasPrefix("mcp__\($0)__") }
    }

    /// The video editor's server key (also used by labels).
    static let windowServerKey = "catalog-editor"
}

extension AgentBackend {
    /// Claude Code and Codex: subscription CLIs that take MCP servers on their command line.
    var isCLI: Bool {
        switch self {
        case .claudeCode, .codex: true
        case .claudeAPI, .apple: false
        }
    }
}
