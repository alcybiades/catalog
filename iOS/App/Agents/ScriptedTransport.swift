import Foundation
import CatalogCore

/// A stand-in agent backend for tests and screenshots: streams a scripted
/// reply, running real file tools (inside the request's scope, through the
/// same approval gate as a live turn) where the script says, so the chat
/// shows the same activity a live turn would. No network, no key.
struct ScriptedTransport: AgentTransport {
    enum Step: Sendable {
        case text(String)
        /// A file tool call: name and JSON input. If it fails (or the user
        /// declines it) and `ifFailed` is set, that text is said instead
        /// and the script stops.
        case tool(String, String, ifFailed: String? = nil)
        /// Fails the turn with this error.
        case fail(AgentError)
        /// Waits (the model thinking), for staged screenshots.
        case pause(Double)
        /// A tool call that takes `seconds` before it runs (its headline shows meanwhile).
        case slowTool(String, String, seconds: Double)
    }

    var steps: [Step]
    /// Pause between streamed words, so streaming is visible.
    var wordDelay: Duration = .milliseconds(25)
    /// Picks the steps per request instead (group chats: who is speaking, and why).
    var script: (@Sendable (AgentTurnRequest) -> [Step])?
    /// Every request it was given, for tests.
    let log = RequestLog()
    /// Staging "Stopping…": how long a cancelled run takes to end.
    var stopDelay: Double = 0

    init(steps: [Step], wordDelay: Duration = .milliseconds(25)) {
        self.steps = steps
        self.wordDelay = wordDelay
    }

    init(wordDelay: Duration = .milliseconds(25), script: @escaping @Sendable (AgentTurnRequest) -> [Step]) {
        steps = []
        self.wordDelay = wordDelay
        self.script = script
    }

    final class RequestLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [AgentTurnRequest] = []
        var requests: [AgentTurnRequest] { lock.withLock { stored } }
        func add(_ request: AgentTurnRequest) { lock.withLock { stored.append(request) } }
    }

    static let demo = ScriptedTransport(steps: demoSteps)

    static let demoSteps: [Step] = [
        .tool("list_directory", #"{"path": "."}"#),
        .text("I looked through the folder. **Welcome.md** has your open tasks, and *Reading List.md* tracks four books. Want me to add a status column to the reading list?"),
    ]

    /// The `-stub-agent` backend: the fixture agents act their parts, so a
    /// group chat shows a real handoff (Lorekeeper asks @Storyboard for a
    /// clip outline, Storyboard writes it and hands back) and a risky tool
    /// shows its approval card ("tidy" makes Lorekeeper delete Budget.csv).
    static let demoRouter = ScriptedTransport { request in
        let prompt = request.prompt.lowercased()
        switch request.agentName {
        case "Storyboard":
            return [
                .tool("write_file", ##"{"path": "Projects/Kyoto Clip.md", "content": "# Kyoto clip (10 s)\n\n1. Torii gates at sunrise\n2. Philosopher's path, slow pan\n3. Nishiki market close-ups\n4. Lanterns at dusk\n"}"##),
                .text("Outlined a four-shot, 10-second clip in `Projects/Kyoto Clip.md`. @Lorekeeper, it's ready for your trip notes."),
            ]
        case "Lorekeeper":
            if prompt.contains("@storyboard mentioned you") {
                return [.text("Storyboard's outline is in **Projects/Kyoto Clip.md**: torii gates, the philosopher's path, then the market. I linked it from the trip note.")]
            }
            if prompt.contains("clip") || prompt.contains("video") {
                return [.text("I'll gather the Kyoto notes. @Storyboard, please turn *Projects/Kyoto Trip.md* into a short clip outline.")]
            }
            if prompt.contains("tidy") || prompt.contains("delete") {
                return [
                    .tool("delete_file", #"{"path": "Budget.csv"}"#, ifFailed: "Okay, I left **Budget.csv** where it is."),
                    .text("Done: **Budget.csv** is in Recently Deleted if you want it back."),
                ]
            }
            return demoSteps
        default:
            return demoSteps
        }
    }

    func run(_ request: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        log.add(request)
        let steps = script?(request) ?? steps
        let wordDelay = wordDelay
        let stopDelay = stopDelay
        return AsyncThrowingStream { continuation in
            let task = Task {
                var history = request.historyWithPrompt()
                continuation.yield(.history(history.map(JSONValue.init)))
                let tools = request.tools
                var reply = ""
                func say(_ text: String, key: String) async {
                    for word in text.split(separator: " ", omittingEmptySubsequences: false) {
                        if Task.isCancelled { break }
                        let piece = (reply.isEmpty ? "" : " ") + word
                        reply += piece
                        continuation.yield(.text(key: key, delta: piece))
                        if wordDelay > .zero { try? await Task.sleep(for: wordDelay) }
                    }
                }
                run: for (index, step) in steps.enumerated() {
                    if Task.isCancelled { break }
                    switch step {
                    case .text(let text):
                        await say(text, key: "s\(index)")
                    case .pause(let seconds):
                        try? await Task.sleep(for: .seconds(seconds))
                    case .tool, .slowTool:
                        let (name, json, ifFailed): (String, String, String?) = switch step {
                        case .tool(let name, let json, let ifFailed): (name, json, ifFailed)
                        case .slowTool(let name, let json, _): (name, json, nil)
                        default: ("", "{}", nil)
                        }
                        let key = "t\(index)"
                        let input = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] ?? [:]
                        continuation.yield(.toolStarted(key: key, label: AgentFileTools.describe(name, input)))
                        continuation.yield(.toolCall(key: key, name: name, input: JSONValue(input)))
                        if case .slowTool(_, _, let seconds) = step { try? await Task.sleep(for: .seconds(seconds)) }
                        if Task.isCancelled { break run }
                        let outcome = await tools.run(name, input: input)
                        continuation.yield(.toolUpdated(key: key, label: outcome.summary, path: outcome.path))
                        if let change = outcome.change { continuation.yield(.toolChange(key: key, change: change)) }
                        continuation.yield(.toolFinished(key: key, failed: outcome.isError))
                        if outcome.isError, let ifFailed {
                            await say(ifFailed, key: "f\(index)")
                            break run
                        }
                    case .fail(let error):
                        continuation.finish(throwing: error)
                        return
                    }
                }
                if Task.isCancelled {
                    if stopDelay > 0 {
                        // A run that takes a while to wind down (staging "Stopping…").
                        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                            DispatchQueue.global().asyncAfter(deadline: .now() + stopDelay) { done.resume() }
                        }
                    }
                    continuation.finish(throwing: CancellationError())
                    return
                }
                history.append(["role": "assistant", "content": [["type": "text", "text": reply.isEmpty ? "(done)" : reply]]])
                continuation.yield(.history(history.map(JSONValue.init)))
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
