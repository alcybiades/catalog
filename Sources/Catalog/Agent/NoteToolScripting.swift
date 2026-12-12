import AppKit

/// Test-mode scripting for the table tools (`make test-table-mcp`):
///
/// - `--notes-mcp-info <file>`: once the note window is up, writes the table
///   tools' MCP endpoint for its assistant runs (`url`, `port`, `token`,
///   `target`, the open note's `path`) and the `claude` / `codex` command
///   lines and environment a run from that window would use now (scripting
///   plan included, with its scratch folder created), so a script can drive
///   the tools over HTTP or run a real agent from the shell.
/// - Then it polls `<file>.cmd` (a line: `undo`, `redo` or `state`) and
///   answers in `<file>.state` with the open note's buffer, whether it's
///   edited, and its undo name: so a script can check an edit's single undo
///   step without sending the window input.
@MainActor enum NoteToolScripting {
    static let valueFlags: Set<String> = ["--notes-mcp-info"]

    static func run(args: [String], controller: @escaping @MainActor () -> EditorWindowController?) {
        guard AppState.isTesting, let index = args.firstIndex(of: "--notes-mcp-info"), args.indices.contains(index + 1) else { return }
        let info = URL(fileURLWithPath: args[index + 1])
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard let window = controller() else { return }
            await writeInfo(for: window, to: info)
            poll(info: info, controller: controller)
        }
    }

    static func writeInfo(for window: EditorWindowController, to url: URL) async {
        guard let context = window.agent.contextProvider?(), let tools = context.windowTools else { return }
        do {
            let server = try await tools.server()
            let launch = MCPLaunch(servers: [server])
            let backend = AgentBackend.claudeCode(model: "sonnet")
            let scratch = AgentScripting.scratchParent.appendingPathComponent("notes-mcp-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let planned = AgentScripting.plan(for: context, backend: backend, agent: false, scratch: scratch)
            let plan: AgentScripting.Plan? = AgentScripting.isEnabled ? planned.plan : nil
            let directory = plan == nil ? context.workingDirectory : planned.directory
            var systemPrompt = AgentCLIPrompt.instructions + "\n\n" + tools.instructions(backend)
            let scriptingNote = AgentScripting.instructions(plan, backend: backend)
            if !scriptingNote.isEmpty { systemPrompt += "\n\n" + scriptingNote }
            let claude = ClaudeCodeRunner.arguments(model: "sonnet", sessionID: nil, extraDirectory: nil, systemPrompt: systemPrompt,
                                                    mcp: launch, scripting: plan, directory: directory)
            let codex = CodexRunner.arguments(model: "gpt-5", sessionID: nil, directory: directory, extraDirectory: nil, mcp: launch, scripting: plan)
            let json: [String: Any] = [
                "url": server.server.url, "port": Int(AgentToolServer.shared.port ?? 0), "token": AgentToolServer.shared.token,
                "target": NoteTableHub.shared.target(for: window)?.id ?? "",
                "path": context.fileURL?.path ?? NSNull(), "directory": directory.path,
                "scratch": plan?.scratch.path ?? NSNull(),
                "claude": ["arguments": claude.arguments, "environment": claude.environment],
                "codex": ["arguments": codex.arguments, "environment": codex.environment],
            ]
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: url, options: .atomic)
        } catch {
            try? Data("{\"error\": \"\(error.localizedDescription)\"}".utf8).write(to: url)
        }
    }

    private static func poll(info: URL, controller: @escaping @MainActor () -> EditorWindowController?) {
        let command = URL(fileURLWithPath: info.path + ".cmd")
        let state = URL(fileURLWithPath: info.path + ".state")
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let text = try? String(contentsOf: command, encoding: .utf8) else { return }
                try? FileManager.default.removeItem(at: command)
                guard let window = controller() else { return }
                let doc = window.currentDocument
                switch text.trimmingCharacters(in: .whitespacesAndNewlines) {
                case "undo": doc.undoManager.undo()
                case "redo": doc.undoManager.redo()
                default: break
                }
                let json: [String: Any] = ["text": doc.storage.string, "edited": doc.edited,
                                           "undo": doc.undoManager.canUndo ? doc.undoManager.undoActionName : NSNull()]
                if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) {
                    try? data.write(to: state, options: .atomic)
                }
            }
        }
    }
}
