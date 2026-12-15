import Foundation
import Testing
import CatalogCore

/// The agent's file and table tools, and the Messages API tool loop over a
/// recorded stream (no network: live Claude calls are not exercised here).
@Suite struct AgentToolTests {
    let root: URL
    let tools: AgentFileTools

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString)", isDirectory: true)
        root = base.appendingPathComponent("Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try "# List\n\n| Name | Status |\n| --- | --- |\n| A | open |\n| B | done |\n".write(
            to: root.appendingPathComponent("list.md"), atomically: true, encoding: .utf8)
        tools = AgentFileTools(scope: FileScope(root: root))
    }

    private func text(_ outcome: ToolOutcome) -> String {
        outcome.content.compactMap { $0["text"] as? String }.joined()
    }

    @Test func writeReadEditList() async throws {
        var outcome = await tools.run("write_file", input: ["path": "ideas/new.md", "content": "one two"])
        #expect(!outcome.isError)
        #expect(outcome.path == "ideas/new.md")
        outcome = await tools.run("edit_file", input: ["path": "ideas/new.md", "old_text": "two", "new_text": "three"])
        #expect(!outcome.isError)
        outcome = await tools.run("read_file", input: ["path": "ideas/new.md"])
        #expect(text(outcome) == "one three")
        outcome = await tools.run("list_directory", input: [:])
        #expect(text(outcome).contains("ideas/"))
        #expect(text(outcome).contains("list.md"))
        outcome = await tools.run("search_files", input: ["query": "three"])
        #expect(text(outcome).contains("ideas/new.md:1"))
    }

    @Test func toolsRefuseEscapes() async throws {
        let outside = root.deletingLastPathComponent().appendingPathComponent("escaped.md")
        for (name, input) in [
            ("write_file", ["path": "../escaped.md", "content": "x"]),
            ("write_file", ["path": outside.path, "content": "x"]),
            ("read_file", ["path": "../../../../etc/hosts"]),
            ("move_file", ["from": "list.md", "to": "../escaped.md"]),
            ("create_folder", ["path": "../outside-folder"]),
            ("tables_list", ["path": "../list.md"]),
        ] as [(String, [String: Any])] {
            let outcome = await tools.run(name, input: input)
            #expect(outcome.isError, "\(name) \(input)")
        }
        #expect(!FileManager.default.fileExists(atPath: outside.path))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("list.md").path))
    }

    @Test func editRequiresUniqueMatch() async {
        _ = await tools.run("write_file", input: ["path": "a.md", "content": "x x"])
        let outcome = await tools.run("edit_file", input: ["path": "a.md", "old_text": "x", "new_text": "y"])
        #expect(outcome.isError)
        let all = await tools.run("edit_file", input: ["path": "a.md", "old_text": "x", "new_text": "y", "replace_all": true])
        #expect(!all.isError)
    }

    @Test func tableToolsEditTheFile() async throws {
        let listed = await tools.run("tables_list", input: ["path": "list.md"])
        #expect(!listed.isError)
        #expect(text(listed).contains("\"columns\":[\"Name\",\"Status\"]"))
        let edited = await tools.run("tables_edit", input: [
            "path": "list.md",
            "ops": [["op": "set_cells", "table": 1, "updates": [["row": "A", "column": "Status", "value": "done"]]]],
        ])
        #expect(!edited.isError, "\(text(edited))")
        let note = try String(contentsOf: root.appendingPathComponent("list.md"), encoding: .utf8)
        #expect(note.contains("| A | done |"))
    }

    // MARK: The tool loop

    /// Replays one recorded SSE response per request and keeps the requests.
    final class RecordedStreams: MessagesStreaming, @unchecked Sendable {
        var responses: [(Int, [String])]
        var requests: [URLRequest] = []
        init(_ responses: [(Int, [String])]) { self.responses = responses }

        func send(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>) {
            requests.append(request)
            let (status, lines) = responses.removeFirst()
            return (status, AsyncThrowingStream { continuation in
                lines.forEach { continuation.yield($0) }
                continuation.finish()
            })
        }

        func body(_ index: Int) -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: requests[index].httpBody ?? Data())) as? [String: Any] ?? [:]
        }
    }

    static func sse(_ events: [[String: Any]]) -> [String] {
        events.map { "data: " + String(decoding: try! JSONSerialization.data(withJSONObject: $0), as: UTF8.self) }
    }

    static let toolRound = sse([
        ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Saving it."]],
        ["type": "content_block_stop", "index": 0],
        ["type": "content_block_start", "index": 1, "content_block": ["type": "tool_use", "id": "tu_1", "name": "write_file", "input": [:]]],
        ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "{\"path\": \"saved.md\", "]],
        ["type": "content_block_delta", "index": 1, "delta": ["type": "input_json_delta", "partial_json": "\"content\": \"hello\"}"]],
        ["type": "content_block_stop", "index": 1],
        ["type": "message_delta", "delta": ["stop_reason": "tool_use"]],
    ])

    static let answerRound = sse([
        ["type": "content_block_start", "index": 0, "content_block": ["type": "text", "text": ""]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "Done: "]],
        ["type": "content_block_delta", "index": 0, "delta": ["type": "text_delta", "text": "saved.md"]],
        ["type": "content_block_stop", "index": 0],
        ["type": "message_delta", "delta": ["stop_reason": "end_turn"]],
    ])

    @Test func loopRunsToolsAndStreams() async throws {
        let streams = RecordedStreams([(200, Self.toolRound), (200, Self.answerRound)])
        let transport = ClaudeAPITransport(apiKey: { "test-key" }, streaming: streams)
        let request = AgentTurnRequest(model: ClaudeModel.opus.id, systemPrompt: "sys", history: [], prompt: "save hello",
                                       scope: FileScope(root: root))
        var events: [AgentEvent] = []
        for try await event in transport.run(request) { events.append(event) }

        #expect(try String(contentsOf: root.appendingPathComponent("saved.md"), encoding: .utf8) == "hello")
        #expect(events.contains(.toolStarted(key: "0-1", label: "Writing…")))
        #expect(events.contains(.toolUpdated(key: "0-1", label: "Created saved.md", path: "saved.md")))
        #expect(events.contains(.toolFinished(key: "0-1", failed: false)))
        let streamed = events.compactMap { if case .text(_, let delta) = $0 { delta } else { nil } }.joined()
        #expect(streamed == "Saving it.Done: saved.md")

        // History: user, assistant (tool_use), user (tool_result), assistant.
        guard case .history(let history) = events.last(where: { if case .history = $0 { true } else { false } }) else {
            Issue.record("no history"); return
        }
        #expect(history.count == 4)

        // Requests: the model, the key, adaptive thinking, the fallback for Opus, eager tool streaming.
        #expect(streams.requests.count == 2)
        let first = streams.body(0)
        #expect(first["model"] as? String == "claude-opus-5-5")
        #expect(first["fallbacks"] as? String == "default")
        #expect((first["thinking"] as? [String: Any])?["type"] as? String == "adaptive")
        #expect(streams.requests[0].value(forHTTPHeaderField: "x-api-key") == "test-key")
        let tools = first["tools"] as? [[String: Any]] ?? []
        #expect(tools.count == AgentFileTools.fileToolNames.count + AgentFileTools.tableToolNames.count)
        #expect(tools.allSatisfy { $0["eager_input_streaming"] as? Bool == true })
        let secondMessages = streams.body(1)["messages"] as? [[String: Any]] ?? []
        let result = (secondMessages.last?["content"] as? [[String: Any]])?.first
        #expect(result?["type"] as? String == "tool_result")
        #expect(result?["tool_use_id"] as? String == "tu_1")
    }

    @Test func haikuHasNoServerFallback() async throws {
        let streams = RecordedStreams([(200, Self.answerRound)])
        let transport = ClaudeAPITransport(apiKey: { "k" }, streaming: streams)
        let request = AgentTurnRequest(model: ClaudeModel.haiku.id, systemPrompt: "s", history: [], prompt: "hi", scope: FileScope(root: root))
        for try await _ in transport.run(request) {}
        #expect(streams.body(0)["fallbacks"] == nil)
        #expect(streams.requests[0].value(forHTTPHeaderField: "anthropic-beta") == nil)
    }

    @Test func errorsMapToMessages() async {
        let streams = RecordedStreams([(401, ["{\"error\": {\"message\": \"bad key\"}}"])])
        let transport = ClaudeAPITransport(apiKey: { "k" }, streaming: streams)
        let request = AgentTurnRequest(model: ClaudeModel.opus.id, systemPrompt: "s", history: [], prompt: "hi", scope: FileScope(root: root))
        await #expect(throws: AgentError.invalidKey) { for try await _ in transport.run(request) {} }

        let noKey = ClaudeAPITransport(apiKey: { nil }, streaming: streams)
        await #expect(throws: AgentError.needsKey) { for try await _ in noKey.run(request) {} }
    }
}
