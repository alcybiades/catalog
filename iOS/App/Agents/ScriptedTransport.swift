import Foundation
import CatalogCore

/// A stand-in agent backend for tests and screenshots: streams a scripted
/// reply, running real file tools (inside the request's scope) where the
/// script says, so the chat shows the same activity a live turn would.
/// No network, no key.
struct ScriptedTransport: AgentTransport {
    enum Step: Sendable {
        case text(String)
        /// A file tool call: name and JSON input.
        case tool(String, String)
    }

    var steps: [Step]
    /// Pause between streamed words, so streaming is visible.
    var wordDelay: Duration = .milliseconds(25)

    static let demo = ScriptedTransport(steps: [
        .tool("list_directory", #"{"path": "."}"#),
        .text("I looked through the folder. **Welcome.md** has your open tasks, and *Reading List.md* tracks four books. Want me to add a status column to the reading list?"),
    ])

    func run(_ request: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var history = request.history.compactMap { $0.any as? [String: Any] }
                history.append(["role": "user", "content": [["type": "text", "text": request.prompt]]])
                continuation.yield(.history(history.map(JSONValue.init)))
                let tools = AgentFileTools(scope: request.scope)
                var reply = ""
                for (index, step) in steps.enumerated() {
                    if Task.isCancelled { break }
                    switch step {
                    case .text(let text):
                        let key = "s\(index)"
                        for word in text.split(separator: " ", omittingEmptySubsequences: false) {
                            if Task.isCancelled { break }
                            let piece = (reply.isEmpty ? "" : " ") + word
                            reply += piece
                            continuation.yield(.text(key: key, delta: piece))
                            try? await Task.sleep(for: wordDelay)
                        }
                    case .tool(let name, let json):
                        let key = "t\(index)"
                        let input = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
                        continuation.yield(.toolStarted(key: key, label: AgentFileTools.describe(name, input)))
                        let outcome = await tools.run(name, input: input)
                        continuation.yield(.toolUpdated(key: key, label: outcome.summary, path: outcome.path))
                        continuation.yield(.toolFinished(key: key, failed: outcome.isError))
                    }
                }
                history.append(["role": "assistant", "content": [["type": "text", "text": reply]]])
                continuation.yield(.history(history.map(JSONValue.init)))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
