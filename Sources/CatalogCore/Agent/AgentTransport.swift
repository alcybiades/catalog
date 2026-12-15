import Foundation

/// Everything one agent turn needs, whichever transport runs it.
public struct AgentTurnRequest: Sendable {
    /// A Claude model id (`ClaudeModel.id`).
    public var model: String
    public var systemPrompt: String
    /// The Messages API conversation so far (empty for a new chat).
    public var history: [JSONValue]
    /// The user's message.
    public var prompt: String
    /// The folder the file tools may touch.
    public var scope: FileScope

    public init(model: String, systemPrompt: String, history: [JSONValue], prompt: String, scope: FileScope) {
        self.model = model
        self.systemPrompt = systemPrompt
        self.history = history
        self.prompt = prompt
        self.scope = scope
    }
}

/// What a turn reports as it runs. Keys tie updates to the item they started.
public enum AgentEvent: Sendable, Equatable {
    case text(key: String, delta: String)
    case toolStarted(key: String, label: String)
    /// `path` is a file worth opening from the transcript, relative to the scope.
    case toolUpdated(key: String, label: String, path: String?)
    case toolFinished(key: String, failed: Bool)
    /// The Messages API conversation so far; the chat keeps the latest, so a
    /// stopped turn keeps what it got.
    case history([JSONValue])
}

/// Runs agent turns. v1 has one implementation, `ClaudeAPITransport` (the
/// phone calls the Messages API itself with the user's key); tests use a
/// scripted one. A remote transport (a Mac running Claude Code or Codex for
/// the phone) would conform too: it receives the same request and streams
/// the same events, so the chat UI doesn't change.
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
        var history: [[String: Any]] = request.history.compactMap { $0.any as? [String: Any] }
        history.append(["role": "user", "content": [["type": "text", "text": request.prompt]]])
        emit(.history(history.map(JSONValue.init)))

        let tools = AgentFileTools(scope: request.scope)
        for round in 0..<maxRounds {
            var toolKeys: [Int: String] = [:]
            let turn = try await ClaudeMessages.turn(apiKey: key, model: model, system: request.systemPrompt, messages: history,
                                                     tools: AgentFileTools.definitions, streaming: streaming) { event in
                switch event {
                case .blockStarted(let index, "tool_use", let name):
                    toolKeys[index] = "\(round)-\(index)"
                    emit(.toolStarted(key: "\(round)-\(index)", label: AgentFileTools.pendingLabel(name ?? "tool")))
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
                if let key { emit(.toolUpdated(key: key, label: AgentFileTools.describe(name, input), path: nil)) }
                let outcome: ToolOutcome
                if let raw = call[ClaudeMessages.invalidInputKey] as? String {
                    outcome = .failure("The tool input was not valid JSON, so nothing ran. Received: \(raw.prefix(2000))",
                                       summary: "Invalid tool input")
                } else {
                    outcome = await tools.run(name, input: input)
                }
                if let key {
                    emit(.toolUpdated(key: key, label: outcome.summary, path: outcome.path))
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
