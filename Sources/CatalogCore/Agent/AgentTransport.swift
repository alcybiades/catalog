import Foundation

/// Everything one agent turn needs, whichever transport runs it. In a group
/// chat each agent's thread runs its own turns: the request names who is
/// speaking (`agentID`, `agentName`), carries that thread's history and the
/// catch-up prompt the chat built for it (`AgentTurnPrompt`). Routing
/// (mentions, handoffs, hop budget) stays in the chat, so a transport only
/// ever runs one participant's turn.
public struct AgentTurnRequest: Sendable {
    /// A Claude model id (`ClaudeModel.id`).
    public var model: String
    public var systemPrompt: String
    /// The thread's Messages API conversation so far (empty for a new thread).
    public var history: [JSONValue]
    /// The thread's message: the chat since it last spoke, and why it's up.
    public var prompt: String
    /// The folder the file tools may touch.
    public var scope: FileScope
    /// The agent taking this turn (nil: the generic assistant).
    public var agentID: UUID?
    public var agentName: String?
    /// Its own folder, relative to the scope (`agent-memories/Name`), which it may change freely.
    public var agentFolder: String?
    /// Photos and files the user attached that this thread hasn't seen yet.
    public var attachments: [AgentAttachment]
    /// Asks the user before a risky tool runs (an approval card). nil: risky
    /// tools fail with a message saying approval wasn't available.
    public var approve: AgentApprover?
    /// Remembered "Always allow" rules for this agent in this folder.
    public var rules: [PermissionRule]

    public init(model: String, systemPrompt: String, history: [JSONValue], prompt: String, scope: FileScope,
                agentID: UUID? = nil, agentName: String? = nil, agentFolder: String? = nil,
                attachments: [AgentAttachment] = [], approve: AgentApprover? = nil, rules: [PermissionRule] = []) {
        self.model = model
        self.systemPrompt = systemPrompt
        self.history = history
        self.prompt = prompt
        self.scope = scope
        self.agentID = agentID
        self.agentName = agentName
        self.agentFolder = agentFolder
        self.attachments = attachments
        self.approve = approve
        self.rules = rules
    }

    /// The file tools for this turn, with its approver and rules.
    public var tools: AgentFileTools {
        let rules = rules
        return AgentFileTools(scope: scope, agentFolder: agentFolder, approve: approve, rules: { rules })
    }

    /// The thread's history plus this turn's user message. When the history
    /// already ends with a user message (a turn stopped before Claude
    /// answered), the new content joins it: the API rejects two user
    /// messages in a row.
    public func historyWithPrompt() -> [[String: Any]] {
        var history: [[String: Any]] = self.history.compactMap { $0.any as? [String: Any] }
        var content: [[String: Any]] = attachments.filter(\.goesBeforeText).map(\.block)
        content.append(["type": "text", "text": prompt])
        content += attachments.filter { !$0.goesBeforeText }.map(\.block)
        if let last = history.last, last["role"] as? String == "user" {
            var previous = last["content"] as? [[String: Any]] ?? (last["content"] as? String).map { [["type": "text", "text": $0]] } ?? []
            previous += content
            history[history.count - 1] = ["role": "user", "content": previous]
        } else {
            history.append(["role": "user", "content": content])
        }
        return history
    }
}

/// Something the user attached to a message, as sent to Claude.
public enum AgentAttachment: Sendable, Equatable {
    /// A photo or image, already downscaled (`AgentImage.jpeg`).
    case image(name: String, jpeg: Data)
    case pdf(name: String, data: Data)
    /// A text file's contents.
    case text(name: String, text: String)

    public var name: String {
        switch self {
        case .image(let name, _), .pdf(let name, _), .text(let name, _): name
        }
    }

    /// PDFs go before the text that asks about them (as the API recommends).
    var goesBeforeText: Bool { if case .pdf = self { true } else { false } }

    public var block: [String: Any] {
        switch self {
        case .image(_, let jpeg): AgentImage.block(jpeg)
        case .pdf(let name, let data): AgentPDF.block(data, title: name)
        case .text(let name, let text): ["type": "text", "text": "<attachment name=\"\(name)\">\n\(text)\n</attachment>"]
        }
    }
}

/// What a turn reports as it runs. Keys tie updates to the item they started.
public enum AgentEvent: Sendable, Equatable {
    case text(key: String, delta: String)
    case toolStarted(key: String, label: String)
    /// The call's tool name and input (an empty object until the input has
    /// streamed in), for the chat's plain-language headline and the
    /// details view's exact input.
    case toolCall(key: String, name: String, input: JSONValue)
    /// `path` is a file worth opening from the transcript, relative to the scope.
    case toolUpdated(key: String, label: String, path: String?)
    case toolFinished(key: String, failed: Bool)
    /// What the tool changed in the folder (a write, edit or move), for a diff and undo.
    case toolChange(key: String, change: FileChange)
    /// The Messages API conversation so far; the chat keeps the latest, so a
    /// stopped turn keeps what it got.
    case history([JSONValue])
}

/// Runs agent turns. One implementation ships, `ClaudeAPITransport` (the
/// phone calls the Messages API itself with the user's key); tests use a
/// scripted one. Later transports conform the same way: a remote Mac agent
/// (Claude Code or Codex on the user's Mac) or a cloud agent (MCP / a hosted
/// API) would receive the same request, stream the same events, forward
/// approval asks through `request.approve`, and report history only if it
/// has a Messages API history to keep (a remote one may keep its session
/// server-side and send none). Cancelling the stream must stop the turn.
public protocol AgentTransport: Sendable {
    func run(_ request: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error>
}

/// The Messages API's agentic loop on the device: stream a response, run the
/// file and table tools it calls inside the request's scope, send the results
/// back, until it answers. Adapted from the Mac's `ClaudeAPITurn`
/// (AgentThread.swift), minus MCP servers and window tools.
public struct ClaudeAPITransport: AgentTransport {
    public let apiKey: @Sendable () -> String?
    public let streaming: MessagesStreaming
    public let maxRounds: Int

    public init(apiKey: @escaping @Sendable () -> String?, streaming: MessagesStreaming = URLSessionMessagesStreaming(), maxRounds: Int = 40) {
        self.apiKey = apiKey
        self.streaming = streaming
        self.maxRounds = maxRounds
    }

    public func run(_ request: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await loop(request) { continuation.yield($0) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    func loop(_ request: AgentTurnRequest, emit: (AgentEvent) -> Void) async throws {
        guard let key = apiKey(), !key.isEmpty else { throw AgentError.needsKey }
        let model = ClaudeModel.named(request.model)
        var history = request.historyWithPrompt()
        emit(.history(history.map(JSONValue.init)))

        let tools = request.tools
        for round in 0..<maxRounds {
            var toolKeys: [Int: String] = [:]
            let turn = try await ClaudeMessages.turn(apiKey: key, model: model, system: request.systemPrompt, messages: history,
                                                     tools: AgentFileTools.definitions, streaming: streaming) { event in
                switch event {
                case .blockStarted(let index, "tool_use", let name):
                    toolKeys[index] = "\(round)-\(index)"
                    emit(.toolStarted(key: "\(round)-\(index)", label: AgentFileTools.pendingLabel(name ?? "tool")))
                    emit(.toolCall(key: "\(round)-\(index)", name: name ?? "tool", input: JSONValue([String: Any]())))
                case .textDelta(let index, let text):
                    emit(.text(key: "\(round)-\(index)", delta: text))
                default:
                    break
                }
            }
            history.append(["role": "assistant", "content": turn.content.map {
                var block = $0
                block[ClaudeMessages.invalidInputKey] = nil
                return block
            }])
            emit(.history(history.map(JSONValue.init)))

            switch turn.stopReason {
            case "tool_use":
                break
            case "pause_turn":
                continue
            case "refusal":
                throw AgentError.refused
            case "max_tokens" where turn.content.contains(where: { $0["type"] as? String == "tool_use" }):
                throw AgentError.api("The response was cut off before a file change finished. Try asking for a smaller change.")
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
                    emit(.toolCall(key: key, name: name, input: JSONValue(input)))
                    emit(.toolUpdated(key: key, label: AgentFileTools.describe(name, input), path: nil))
                }
                let outcome: ToolOutcome
                if let raw = call[ClaudeMessages.invalidInputKey] as? String {
                    outcome = .failure("The tool input was not valid JSON, so nothing ran. Received: \(raw.prefix(2000))",
                                       summary: "Invalid tool input")
                } else {
                    outcome = await tools.run(name, input: input)
                }
                if let key {
                    emit(.toolUpdated(key: key, label: outcome.summary, path: outcome.path))
                    if let change = outcome.change { emit(.toolChange(key: key, change: change)) }
                    emit(.toolFinished(key: key, failed: outcome.isError))
                }
                var result: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": outcome.content]
                if outcome.isError { result["is_error"] = true }
                results.append(result)
            }
            history.append(["role": "user", "content": results])
            emit(.history(history.map(JSONValue.init)))
        }
        throw AgentError.api("Stopped after many steps. Ask again to continue.")
    }
}
