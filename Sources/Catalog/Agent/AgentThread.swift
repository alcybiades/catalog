import Foundation
import AppKit

// MARK: - Turns

/// Everything one turn needs, whichever backend (or, later, remote host) runs it.
struct AgentTurnRequest {
    var backend: AgentBackend
    /// The user message: the <context> block, then what the thread hasn't seen.
    var prompt: String
    /// Claude Code appends it to its own; the API sends it as `system`.
    /// Codex has no flag that survives a resume, so the thread puts it in
    /// the prompt instead, whenever it changes.
    var systemPrompt: String
    /// Claude Code and Codex: the session to resume.
    var sessionID: String?
    /// Claude API: the conversation so far.
    var history: [[String: Any]]
    /// Where the CLI runs and file tools act.
    var directory: URL
    /// The open file's folder, when outside `directory`.
    var extraDirectory: URL?
    /// Images attached to the message.
    var images: [URL]
    /// PDFs attached to the message (the Claude API only; the CLIs read
    /// them from disk).
    var documents: [URL] = []
    /// The open note or image, which the API's tools may edit wherever it is.
    var openFile: URL?
    /// The window's own tools (the video editor's, a note window's tables), added to this run only.
    var windowTools: AgentWindowTools? = nil
    /// Sandboxed scripting for the CLIs (nil: off, as before).
    var scripting: AgentScripting.Plan? = nil
    /// Permission prompts and `request_access` for this run (cards in the chat).
    var permissions: AgentPermissionRun? = nil
    /// Opens a file in a tab (the API's file tools).
    var openInTab: @MainActor (URL) -> Void
}

/// Runs one turn, reporting it as stream events. Tests replace it with a
/// scripted runner; a remote host could later stand in the same way.
protocol AgentTurnRunner: Sendable {
    @MainActor func run(_ request: AgentTurnRequest, onEvent: @MainActor (AgentStreamEvent) -> Void) async throws
}

/// Claude Code, Codex, or the Messages API loop with Catalog's file tools.
struct DefaultAgentTurnRunner: AgentTurnRunner {
    @MainActor func run(_ request: AgentTurnRequest, onEvent: @MainActor (AgentStreamEvent) -> Void) async throws {
        // The MCP servers enabled in Settings, tokens refreshed.
        var mcp = await MCPStore.shared.launch()
        // The window's tools reach the CLIs as one more server (the API calls them in-process).
        if let tools = request.windowTools, request.backend.isCLI {
            do {
                let server = try await tools.server()
                mcp.servers.removeAll { $0.key == server.key }
                mcp.servers.append(server)
            } catch {
                onEvent(.failure("The window's tools couldn't start: \(error.localizedDescription)"))
            }
        }
        // Catalog's permission handler and request_access, one endpoint per run.
        var permissions: AgentPermissionLaunch?
        if let run = request.permissions, request.backend.isCLI {
            do {
                permissions = AgentPermissionLaunch(server: try await run.server(), writeFolders: run.writeFolders, domains: run.domains)
            } catch {
                onEvent(.failure("Catalog’s permission prompts couldn’t start: \(error.localizedDescription)"))
            }
        }
        switch request.backend {
        case .claudeCode(let model):
            try await ClaudeCodeRunner.run(prompt: request.prompt, model: model, sessionID: request.sessionID,
                                           directory: request.directory, extraDirectory: request.extraDirectory,
                                           systemPrompt: request.systemPrompt, mcp: mcp, scripting: request.scripting,
                                           permissions: permissions, answered: { request.permissions?.answered ?? [] }, onEvent: onEvent)
        case .codex(let model):
            try await CodexRunner.run(prompt: request.prompt, model: model, sessionID: request.sessionID,
                                      directory: request.directory, extraDirectory: request.extraDirectory,
                                      images: request.images, mcp: mcp, scripting: request.scripting,
                                      permissions: permissions, onEvent: onEvent)
        case .claudeAPI:
            guard let key = APIKeyStore.key else { throw AssistantError.needsSetup }
            try await ClaudeAPITurn.run(request, apiKey: key, mcp: mcp, onEvent: onEvent)
        case .apple:
            throw AssistantError.api(AgentBackend.agentsUnsupported)
        }
    }
}

/// The Messages API's agentic loop: stream a response, run the file tools
/// it calls, send the results back, until it answers. Reports the history
/// as it grows, so a stopped turn keeps what it got.
@MainActor
enum ClaudeAPITurn {
    static func run(_ request: AgentTurnRequest, apiKey: String, mcp: MCPLaunch,
                    onEvent: @MainActor (AgentStreamEvent) -> Void) async throws {
        var history = request.history
        // Documents go before the text that asks about them.
        var content: [[String: Any]] = request.documents.compactMap { try? AgentDocument.block($0).get() }
        content.append(["type": "text", "text": request.prompt])
        for url in request.images {
            if let image = NSImage(contentsOf: url), let jpeg = AgentImage.jpeg(image) { content.append(AgentImage.block(jpeg)) }
        }
        history.append(["role": "user", "content": content])
        onEvent(.history(history))

        var tools = AgentTools(root: request.directory, openFile: request.openFile, openInTab: request.openInTab)
        // Paths outside the working directory ask the user, as the CLIs do; request_access too.
        let permissions = request.permissions
        tools.access = permissions.map(AgentToolAccess.init)
        let accessDefinitions: [[String: Any]] = permissions == nil ? [] : [[
            "name": "request_access",
            "description": AgentPermissionRun.accessDefinition["description"] as? String ?? "",
            "input_schema": AgentPermissionRun.accessDefinition["inputSchema"] as? [String: Any] ?? [:],
        ]]
        let windowTools = request.windowTools
        let windowToolNames = Set((windowTools?.definitions ?? []).compactMap { $0["name"] as? String })
        // The MCP connector: Anthropic calls remote servers' tools itself.
        let connector = mcp.messagesAPI()
        let names = mcp.displayNames
        for round in 0..<40 {
            var toolKeys: [Int: String] = [:]
            let turn = try await ClaudeAgent.turn(apiKey: apiKey, system: request.systemPrompt, messages: history,
                                                  tools: AgentTools.definitions + accessDefinitions + (windowTools?.definitions ?? []) + connector.toolsets,
                                                  mcpServers: connector.servers) { event in
                switch event {
                case .blockStarted(let index, "tool_use", let name):
                    toolKeys[index] = "\(round)-\(index)"
                    onEvent(.toolStarted(key: "\(round)-\(index)", label: pendingLabel(name ?? "tool")))
                    onEvent(.toolCall(key: "\(round)-\(index)", name: name ?? "tool", input: [:]))
                case .textDelta(let index, let text):
                    onEvent(.text(key: "\(round)-\(index)", delta: text))
                case .serverBlock(_, let block):
                    if block["type"] as? String == "mcp_tool_use", let id = block["id"] as? String {
                        let server = block["server_name"] as? String ?? ""
                        onEvent(.toolStarted(key: id, label: MCPToolLabel.label(server: names[server] ?? server, tool: block["name"] as? String ?? "",
                                                                               input: block["input"] as? [String: Any] ?? [:])))
                        onEvent(.toolCall(key: id, name: "mcp__\(server)__\(block["name"] as? String ?? "")",
                                          input: block["input"] as? [String: Any] ?? [:]))
                    } else if let id = block["tool_use_id"] as? String {
                        let failed = block["is_error"] as? Bool == true
                        let media = failed ? [] : AgentMediaParser.references(inToolResult: block["content"], directory: request.directory,
                                                                               cache: AgentMediaLoader.directory)
                        if !media.isEmpty { onEvent(.toolMedia(key: id, media: media)) }
                        onEvent(.toolFinished(key: id, failed: failed, changedFiles: false))
                    }
                default:
                    break
                }
            }
            history.append(["role": "assistant", "content": turn.content.map {
                var block = $0
                block[ClaudeAgent.invalidInputKey] = nil
                return block
            }])
            onEvent(.history(history))

            switch turn.stopReason {
            case "tool_use":
                break
            case "pause_turn":
                // A long server-side (MCP) turn paused: send it back to continue.
                continue
            case "refusal":
                throw AssistantError.refused
            case "max_tokens" where turn.content.contains(where: { $0["type"] as? String == "tool_use" }):
                throw AssistantError.api("The response was cut off before a file change finished. Try asking for a smaller change.")
            default:
                return
            }

            var results: [[String: Any]] = []
            let calls = turn.content.filter { $0["type"] as? String == "tool_use" }
            let keys = toolKeys.keys.sorted().compactMap { toolKeys[$0] }
            for (offset, call) in calls.enumerated() {
                try Task.checkCancellation()
                let id = call["id"] as? String ?? ""
                let name = call["name"] as? String ?? ""
                let input = call["input"] as? [String: Any] ?? [:]
                let key = offset < keys.count ? keys[offset] : nil
                if let key {
                    onEvent(.toolCall(key: key, name: name, input: input))
                    onEvent(.toolUpdated(key: key, label: AgentTools.describe(name, input), url: nil))
                }
                let outcome: ToolOutcome
                if let raw = call[ClaudeAgent.invalidInputKey] as? String {
                    outcome = .failure("The tool input was not valid JSON, so nothing ran. Received: \(raw.prefix(2000))",
                                       summary: "Invalid tool input")
                } else if let windowTools, windowToolNames.contains(name) {
                    outcome = await windowTools.call(name, input)
                } else if name == "request_access", let permissions {
                    outcome = await permissions.requestAccess(input)
                } else {
                    outcome = await tools.run(name, input: input)
                }
                if let key {
                    if windowToolNames.contains(name), !outcome.isError,
                       case let media = AgentMediaParser.references(inToolResult: AgentWindowTools.transcriptContent(outcome.content),
                                                                    directory: nil, cache: AgentMediaLoader.directory), !media.isEmpty {
                        onEvent(.toolMedia(key: key, media: media))
                    }
                    onEvent(.toolUpdated(key: key, label: outcome.summary, url: outcome.url))
                    onEvent(.toolFinished(key: key, failed: outcome.isError, changedFiles: false))
                }
                var result: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": outcome.content]
                if outcome.isError { result["is_error"] = true }
                results.append(result)
            }
            history.append(["role": "user", "content": results])
            onEvent(.history(history))
        }
        throw AssistantError.api("Stopped after many steps. Ask again to continue.")
    }

    private static func pendingLabel(_ name: String) -> String {
        AgentTools.describe(name, [:]).replacingOccurrences(of: " .", with: "…")
    }
}

extension AgentBackend {
    static let agentsUnsupported = "Apple Intelligence can’t run agents. Choose Claude or Codex in the model menu to chat with them."
}

// MARK: - Threads

/// One participant's private model session inside a chat: the generic
/// assistant's (no profile) or an agent's. The chat's transcript is shared;
/// what each thread has read of it, and what waits for it, is its own.
@MainActor @Observable
final class AgentThread {
    /// nil for the generic assistant.
    let agentID: UUID?
    /// How many of the chat's messages it has read (see `AgentConversation.messages`).
    var cursor = 0
    /// Who has @mentioned it since its last turn.
    var inbox: [UUID] = []
    private(set) var isRunning = false
    /// The latest item its running turn added, for the typing indicator.
    var activeItem: UUID?
    /// The user cut off its last turn; the next prompt says so.
    var wasInterrupted = false
    /// The user wrote to it while it was busy: a turn to start once it's
    /// free. `direct` when the message named it (or it's alone with the user).
    var pendingHuman: Bool?
    /// The running turn: its id and when it began (the moment the user sent).
    private(set) var turn: AgentTurnStamp?
    /// Stop was pressed; the run hasn't ended yet.
    var isStopping = false
    /// The model's latest reasoning this turn, when the backend shows it.
    var reasoning: String?

    @ObservationIgnored var cliSessionID: String?
    @ObservationIgnored var history: [[String: Any]] = []
    /// Digest of the text last sent per context, so unchanged articles and
    /// notes aren't resent every turn (they stay cached in the prefix).
    @ObservationIgnored var sentDigests: [String: String] = [:]
    @ObservationIgnored var sentImages: Set<String> = []
    /// Codex: the instructions last put in a prompt.
    @ObservationIgnored var sentInstructions: String?
    /// MCP servers already reported as needing sign-in here.
    @ObservationIgnored var reportedServers: Set<String> = []
    @ObservationIgnored var task: Task<Void, Never>?
    /// The items the running turn added.
    @ObservationIgnored var turnItems: [UUID] = []
    /// Names its scripting scratch folder, stable for the thread so the
    /// system prompt naming it doesn't change every turn.
    @ObservationIgnored let scratchName = UUID().uuidString
    /// Access the user granted in this chat (not remembered): later turns start with it.
    @ObservationIgnored var grants: [PermissionRule] = []
    /// Why a turn should follow this one without the user writing: access
    /// granted that only a new turn can use, or a blocked step to retry.
    @ObservationIgnored var followUp: String?
    /// What this turn already showed as blocked, so a card shows once.
    @ObservationIgnored var blockedSubjects: Set<String> = []

    init(agentID: UUID?) {
        self.agentID = agentID
    }

    func began() {
        isRunning = true
        wasInterrupted = false
        turnItems = []
        activeItem = nil
        blockedSubjects = []
        turn = AgentTurnStamp(id: UUID(), started: Date())
        isStopping = false
        reasoning = nil
    }

    /// Scripting (test mode): shows the thread working since `started`
    /// without a run, for staged transcripts.
    func stage(started: Date) {
        began()
        turn = AgentTurnStamp(id: turn?.id ?? UUID(), started: started)
    }

    func ended() {
        isRunning = false
        task = nil
        activeItem = nil
        turn = nil
        isStopping = false
        reasoning = nil
    }

    /// Forgets the model session (the CLI lost it): everything goes again.
    func resetSession() {
        cliSessionID = nil
        sentDigests.removeAll()
        sentInstructions = nil
    }

    var record: ChatRecord.Thread {
        ChatRecord.Thread(cliSessionID: cliSessionID, history: history.isEmpty ? nil : history.map(JSONValue.init),
                          cursor: cursor, inbox: inbox.isEmpty ? nil : inbox,
                          interrupted: wasInterrupted ? true : nil)
    }

    convenience init(agentID: UUID?, record: ChatRecord.Thread?) {
        self.init(agentID: agentID)
        cliSessionID = record?.cliSessionID
        history = (record?.history ?? []).compactMap { $0.any as? [String: Any] }
        cursor = record?.cursor ?? 0
        inbox = record?.inbox ?? []
        wasInterrupted = record?.interrupted ?? false
    }
}

// MARK: - Mentions

/// @mentions of agents by name. Names may have spaces, so after each "@"
/// that starts a word the longest matching name wins, ignoring case and
/// diacritics, as long as it ends at a word boundary.
enum AgentMentions {
    struct Match: Equatable {
        let range: Range<String.Index>
        let id: UUID
    }

    static func matches(in text: String, among agents: [(id: UUID, name: String)]) -> [Match] {
        let candidates = agents.filter { !$0.name.isEmpty }.sorted { $0.name.count > $1.name.count }
        var found: [Match] = []
        var index = text.startIndex
        while let at = text[index...].firstIndex(of: "@") {
            index = text.index(after: at)
            // "name@example.com" isn't a mention.
            if at > text.startIndex, isNameCharacter(text[text.index(before: at)]) { continue }
            for candidate in candidates {
                guard let end = text.index(index, offsetBy: candidate.name.count, limitedBy: text.endIndex),
                      text[index..<end].compare(candidate.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame,
                      end == text.endIndex || !isNameCharacter(text[end]) else { continue }
                found.append(Match(range: at..<end, id: candidate.id))
                index = end
                break
            }
        }
        return found
    }

    /// The agents mentioned, in order of first mention.
    static func mentioned(in text: String, among agents: [(id: UUID, name: String)]) -> [UUID] {
        var seen = Set<UUID>()
        return matches(in: text, among: agents).map(\.id).filter { seen.insert($0).inserted }
    }

    /// The name being typed after an "@" at the end of `draft`, if any:
    /// the "@" starts a word and no newline follows it.
    static func partial(in draft: String) -> (range: Range<String.Index>, query: String)? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex, isNameCharacter(draft[draft.index(before: at)]) { return nil }
        let query = draft[draft.index(after: at)...]
        guard !query.contains(where: \.isNewline), query.count <= 64 else { return nil }
        return (at..<draft.endIndex, String(query))
    }

    /// `draft` with the "@" being typed completed to `name`, then a space.
    static func completing(_ draft: String, with name: String) -> String {
        guard let partial = partial(in: draft) else { return draft }
        return draft.replacingCharacters(in: partial.range, with: "@" + name + " ")
    }

    /// Names that complete `query`, shortest first.
    static func completions(for query: String, among names: [String]) -> [String] {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .anchored]
        return names.filter { query.isEmpty || $0.range(of: query, options: options) != nil }
            .sorted { $0.count != $1.count ? $0.count < $1.count : $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }
}

// MARK: - The per-turn prompt

/// What a thread reads at the start of a turn, after the <context> block:
/// the chat's messages since its last turn as `Name: text`, then why it is up.
enum AgentTurnPrompt {
    /// Why a thread is taking a turn.
    struct Reason: Equatable {
        /// The user wrote; `direct` when the message named this agent (or
        /// it is the only one in the chat), else it went to everyone.
        var human: Bool?
        /// Who @mentioned it, in order.
        var mentionedBy: [String] = []
        var interrupted = false
        /// Catalog's own note: access the user granted, a blocked step to retry.
        var note: String? = nil
    }

    struct Message: Equatable {
        var name: String
        var text: String
    }

    /// The latest messages a thread catches up on; older ones are summarized as omitted.
    static let catchUpLimit = 30
    static let catchUpCharacters = 24_000

    static func body(_ messages: [Message], reason: Reason) -> String {
        var kept: [Message] = []
        var characters = 0
        for message in messages.reversed() {
            characters += message.name.count + message.text.count + 2
            guard kept.count < catchUpLimit, kept.isEmpty || characters <= catchUpCharacters else { break }
            kept.insert(message, at: 0)
        }
        var lines: [String] = []
        let omitted = messages.count - kept.count
        if omitted > 0 {
            lines.append("(\(omitted) earlier message\(omitted == 1 ? "" : "s") in this chat \(omitted == 1 ? "is" : "are") omitted. Ask the user if you need them.)")
            lines.append("")
        }
        lines += kept.map { "\($0.name): \($0.text)" }
        let why = line(for: reason)
        if !why.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines.append(why)
        }
        return lines.joined(separator: "\n")
    }

    /// "The user interrupted your previous reply. The user wrote to you. @Scout mentioned you."
    static func line(for reason: Reason) -> String {
        var parts: [String] = []
        if reason.interrupted { parts.append("The user interrupted your previous reply.") }
        switch reason.human {
        case true?: parts.append("The user wrote to you.")
        case false?: parts.append("The user wrote to everyone in the chat.")
        case nil: break
        }
        if !reason.mentionedBy.isEmpty {
            let names = reason.mentionedBy.map { "@" + $0 }
            let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
            parts.append("\(list) mentioned you.")
        }
        if let note = reason.note { parts.append(note) }
        return parts.joined(separator: " ")
    }
}
