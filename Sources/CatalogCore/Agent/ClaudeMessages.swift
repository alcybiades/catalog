import Foundation

// Adapted from Sources/Catalog/Agent/ClaudeAgent.swift: the raw-HTTP
// streaming client for the Messages API (there is no official Swift SDK, so
// it speaks SSE directly). Changes from the Mac: the model is a parameter
// (with per-model request options), the HTTP layer sits behind
// `MessagesStreaming` so tests replay recorded streams, no MCP connector,
// and it isn't tied to the main actor.

/// The Claude models the app offers.
public struct ClaudeModel: Identifiable, Hashable, Sendable {
    public let id: String
    public let name: String
    public let detail: String
    /// Whether the API's server-side refusal fallback (`fallbacks: "default"`) applies.
    public let serverFallback: Bool

    public static let opus = ClaudeModel(id: "claude-opus-5-5", name: "Opus 5.5", detail: "Best for most work", serverFallback: true)
    public static let sonnet = ClaudeModel(id: "claude-sonnet-5-5", name: "Sonnet 5.5", detail: "Fast and capable", serverFallback: true)
    public static let haiku = ClaudeModel(id: "claude-haiku-5-5", name: "Haiku 5.5", detail: "Fastest, lowest cost", serverFallback: false)
    public static let fable = ClaudeModel(id: "claude-fable-5-2", name: "Fable 5.2", detail: "Most capable, slower and costlier", serverFallback: true)

    public static let all: [ClaudeModel] = [opus, sonnet, haiku, fable]
    public static let defaultModel = opus

    public static func named(_ id: String?) -> ClaudeModel {
        all.first { $0.id == id } ?? defaultModel
    }
}

public enum AgentError: Error, LocalizedError, Equatable, Sendable {
    case needsKey
    case invalidKey
    case rateLimited
    case overloaded
    case refused
    case api(String)

    public var errorDescription: String? {
        switch self {
        case .needsKey: "Add your Claude API key in Settings to talk to agents."
        case .invalidKey: "Claude didn’t accept the API key. Check it in Settings."
        case .rateLimited: "Claude is rate limiting this key. Try again in a minute."
        case .overloaded: "Claude is overloaded right now. Try again shortly."
        case .refused: "Claude declined to answer that."
        case .api(let message): message
        }
    }
}

/// The HTTP layer under the client: sends a request and returns its status
/// and the response body's lines. Tests replace it with recorded streams.
public protocol MessagesStreaming: Sendable {
    func send(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>)
}

public struct URLSessionMessagesStreaming: MessagesStreaming {
    public init() {}

    public func send(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>) {
        let (bytes, response) = try await URLSession.shared.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw AgentError.api("No response from Claude.") }
        let stream = AsyncThrowingStream<String, Error> { continuation in
            let task = Task {
                do {
                    for try await line in bytes.lines { continuation.yield(line) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
        return (http.statusCode, stream)
    }
}

public enum ClaudeMessages {
    static let endpoint = URL(string: "https://api.anthropic.com/v1/messages")!
    static let fallbackBeta = "server-side-fallback-2026-07-01"

    enum Event {
        case blockStarted(index: Int, type: String, name: String?)
        case textDelta(index: Int, text: String)
    }

    struct Turn {
        /// The assistant content to append to history.
        var content: [[String: Any]]
        var stopReason: String?
    }

    /// Marks a tool_use whose streamed input wasn't valid JSON (stripped
    /// before the block is echoed back).
    static let invalidInputKey = "_write_invalid_input"

    /// The request body for one streamed response.
    static func body(model: ClaudeModel, system: String, messages: [[String: Any]], tools: [[String: Any]]) -> [String: Any] {
        var body: [String: Any] = [
            "model": model.id,
            "max_tokens": 64000,
            "stream": true,
            "thinking": ["type": "adaptive"],
            "output_config": ["effort": "medium"],
            "cache_control": ["type": "ephemeral"],
            "system": [["type": "text", "text": system]],
            "tools": tools,
            "messages": messages,
        ]
        if model.serverFallback { body["fallbacks"] = "default" }
        return body
    }

    static func request(apiKey: String, model: ClaudeModel, body: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.timeoutInterval = 600
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        if model.serverFallback { request.setValue(fallbackBeta, forHTTPHeaderField: "anthropic-beta") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Streams one response. History is append-only: the returned blocks
    /// (thinking with signatures included) are echoed back verbatim next turn.
    static func turn(apiKey: String, model: ClaudeModel, system: String, messages: [[String: Any]], tools: [[String: Any]],
                     streaming: MessagesStreaming, onEvent: (Event) -> Void) async throws -> Turn {
        let request = try request(apiKey: apiKey, model: model, body: body(model: model, system: system, messages: messages, tools: tools))
        let (status, lines) = try await streaming.send(request)
        if status != 200 {
            var text = ""
            for try await line in lines { text += line }
            throw error(status: status, body: Data(text.utf8))
        }

        var blocks: [Int: [String: Any]] = [:]
        var partialJSON: [Int: String] = [:]
        var stopReason: String?
        for try await line in lines {
            try Task.checkCancellation()
            guard line.hasPrefix("data:") else { continue }
            let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard let data = payload.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = event["type"] as? String else { continue }
            let index = event["index"] as? Int ?? 0
            switch type {
            case "content_block_start":
                guard let block = event["content_block"] as? [String: Any], let blockType = block["type"] as? String else { continue }
                blocks[index] = block
                if blockType == "tool_use" { partialJSON[index] = "" }
                onEvent(.blockStarted(index: index, type: blockType, name: block["name"] as? String))
            case "content_block_delta":
                guard let delta = event["delta"] as? [String: Any], var block = blocks[index] else { continue }
                switch delta["type"] as? String {
                case "text_delta":
                    let piece = delta["text"] as? String ?? ""
                    block["text"] = (block["text"] as? String ?? "") + piece
                    onEvent(.textDelta(index: index, text: piece))
                case "thinking_delta":
                    block["thinking"] = (block["thinking"] as? String ?? "") + (delta["thinking"] as? String ?? "")
                case "signature_delta":
                    block["signature"] = (block["signature"] as? String ?? "") + (delta["signature"] as? String ?? "")
                case "input_json_delta":
                    partialJSON[index, default: ""] += delta["partial_json"] as? String ?? ""
                default:
                    break
                }
                blocks[index] = block
            case "content_block_stop":
                // Eager input streaming skips server-side validation: parse
                // strictly here; the tools validate fields before running.
                if var block = blocks[index], block["type"] as? String == "tool_use" {
                    let raw = partialJSON[index] ?? ""
                    if raw.isEmpty {
                        block["input"] = [String: Any]()
                    } else if let data = raw.data(using: .utf8),
                              let input = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        block["input"] = input
                    } else {
                        block["input"] = [String: Any]()
                        block[invalidInputKey] = raw
                    }
                    blocks[index] = block
                }
            case "message_delta":
                if let delta = event["delta"] as? [String: Any], let reason = delta["stop_reason"] as? String {
                    stopReason = reason
                }
            case "error":
                let info = event["error"] as? [String: Any]
                if info?["type"] as? String == "overloaded_error" { throw AgentError.overloaded }
                throw AgentError.api(info?["message"] as? String ?? "Claude ran into an error.")
            default:
                break
            }
        }

        var content = blocks.keys.sorted().compactMap { blocks[$0] }
        // After a mid-output fallback, blocks before the last marker other
        // than text can't be echoed back.
        if let boundary = content.lastIndex(where: { $0["type"] as? String == "fallback" }) {
            content = content.enumerated().compactMap { offset, block in
                guard offset < boundary else { return block }
                return block["type"] as? String == "text" ? block : nil
            }
        }
        // The API rejects empty text blocks in requests.
        content.removeAll { $0["type"] as? String == "text" && ($0["text"] as? String ?? "").isEmpty }
        return Turn(content: content, stopReason: stopReason)
    }

    static func error(status: Int, body: Data) -> AgentError {
        let message = ((try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["error"] as? [String: Any])?["message"] as? String
        switch status {
        case 401, 403: return .invalidKey
        case 429: return .rateLimited
        case 529, 503: return .overloaded
        default: return .api(message ?? "Claude returned an error (\(status)).")
        }
    }
}
