import Foundation

/// What a CLI run reports to the conversation, already mapped from its
/// own event format. Keys tie updates to the item they started.
enum AgentStreamEvent {
    case session(String)
    case text(key: String, delta: String)
    /// Codex reports whole messages rather than deltas.
    case fullText(key: String, text: String)
    case toolStarted(key: String, label: String)
    /// Which tool a started step is and its input so far (sent again once
    /// the input is complete): the status row's headline and the details'
    /// technical line come from it (`AgentHeadline`). Codex's events use
    /// their item type as the name ("command_execution", "file_change", "web_search").
    case toolCall(key: String, name: String, input: [String: Any])
    case toolUpdated(key: String, label: String, url: URL?)
    case toolFinished(key: String, failed: Bool, changedFiles: Bool)
    /// Images or videos a tool returned.
    case toolMedia(key: String, media: [AgentMedia])
    /// How each MCP server connected (Claude Code: "connected", "needs-auth", "failed").
    case mcpStatus([String: String])
    /// A tool is about to write this file: unsaved edits to it go first.
    case willModify(URL)
    case failure(String)
    /// The Messages API conversation so far (Claude API), kept by the thread.
    case history([[String: Any]])
    /// Something the sandbox or the CLI refused without asking: shown as a
    /// "blocked — allow and retry?" card (see `AgentPermissionRun`).
    case blocked(PermissionAsk)
    /// The model's latest reasoning, when the backend shows it (Claude
    /// Code's thinking, Codex's reasoning summaries): the details popover only.
    case reasoning(String)
}

/// Shared instructions for the subscription CLIs.
enum AgentCLIPrompt {
    static let instructions = """
    You are the assistant in the sidebar of Catalog, a Mac app for browsing, reading, and writing creative and research work: Wikipedia, Markdown notes, and images. \
    Each user message starts with a <context> block naming the tab the user has open and the working directory.
    - Questions about "this", "the article", or "the note" mean the open tab. Ground answers in it.
    - When asked to write, save, or change notes, edit the files directly; the user sees changes appear live in \
    their tabs. New notes are Markdown (.md) files with short descriptive names. Don't delete files unless asked.
    - \(AgentCLIPrompt.etiquette)
    - Keep chat replies brief, in light Markdown: **bold**, *italics*, `code`, and "- " bullets. No headings or tables.
    - Link Wikipedia articles as [Name](encyclopedia://wiki/Exact_Article_Title) (underscores for spaces) so they open in Catalog.
    - Images and videos you create or find show inline: give their URL or file path (or a Markdown image) in your reply.
    - \(EmbeddedQuote.agentGuide)
    """

    /// Work quietly: the chat shows a small status while a turn runs, so
    /// text written between steps is noise (docs/multi-agent.md, "Quiet chat").
    static let etiquette = """
    Everything you write is posted to the chat as a message. Work silently: don't announce what you're about to do \
    ("Let me check…", "Now I'll…") or narrate your steps; the chat already shows what you're doing. Write when you have \
    a result, a decision, or a question, and keep it brief. Name files plainly (Hero.md), not as paths or code.
    """
}

// MARK: - Claude Code

/// Runs Claude Code headless (`claude -p … --output-format stream-json`),
/// signed in with the user's Claude subscription.
enum ClaudeCodeRunner {
    /// `systemPrompt` is appended to Claude Code's own on every run, so a
    /// resumed session follows the latest one.
    static func run(prompt: String, model: String, sessionID: String?, directory: URL, extraDirectory: URL?,
                    systemPrompt: String = AgentCLIPrompt.instructions, mcp: MCPLaunch = .empty,
                    scripting: AgentScripting.Plan? = nil, permissions: AgentPermissionLaunch? = nil,
                    answered: @MainActor () -> Set<String> = { [] },
                    onEvent: @MainActor (AgentStreamEvent) -> Void) async throws {
        guard let claude = ShellEnvironment.executable("claude") else {
            throw AssistantError.api("Claude Code isn’t installed. Install it, then sign in from the model menu.")
        }
        let (arguments, environment) = arguments(model: model, sessionID: sessionID, extraDirectory: extraDirectory,
                                                 systemPrompt: systemPrompt, mcp: mcp, scripting: scripting, directory: directory,
                                                 permissions: permissions)
        // An API key in the environment would bill the API instead of the subscription.
        let process = CLIProcess(claude, arguments, directory: directory, input: prompt, removing: ["ANTHROPIC_API_KEY"],
                                 adding: environment)
        let gotResult: Bool
        do {
            gotResult = try await consume(try process.lines(), directory: directory, names: mcp.displayNames,
                                          scope: permissions?.scope, answered: answered, onEvent: onEvent)
        } catch {
            process.terminate()
            throw error
        }
        let status = await process.exitStatus()
        if !gotResult, status != 0, !Task.isCancelled {
            throw AssistantError.api(Self.explain(process.errorOutput, status: status))
        }
    }

    /// Reads Claude Code's stream-json lines into transcript events; true
    /// when a result arrived. Separate from `run` so tests can feed it the
    /// lines a real run printed, through the same parsing.
    static func consume<Lines: AsyncSequence>(_ lines: Lines, directory: URL, names: [String: String], scope: PermissionScope?,
                                              answered: @MainActor () -> Set<String> = { [] },
                                              onEvent: @MainActor (AgentStreamEvent) -> Void) async throws -> Bool where Lines.Element == String {
        var tools: [String: (name: String, input: [String: Any])] = [:]
        var streamedMessages = Set<String>()
        var currentMessage = ""
        var thinking = ""
        /// Tool inputs as they stream, by content block: for early headlines.
        var partialInputs: [Int: (id: String, name: String, json: String, sent: [String: Any])] = [:]
        var gotResult = false
        for try await line in lines {
            try Task.checkCancellation()
            guard let data = line.data(using: .utf8),
                  let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
            // Subagents' own traffic stays out of the transcript.
            if event["parent_tool_use_id"] is String { continue }
            switch event["type"] as? String {
            case "system":
                if let id = event["session_id"] as? String, event["subtype"] as? String == "init" {
                    await onEvent(.session(id))
                    let servers = event["mcp_servers"] as? [[String: Any]] ?? []
                    let states = Dictionary(servers.compactMap { server -> (String, String)? in
                        guard let name = server["name"] as? String, let status = server["status"] as? String else { return nil }
                        return (name, status)
                    }, uniquingKeysWith: { first, _ in first })
                    if !states.isEmpty { await onEvent(.mcpStatus(states)) }
                }
            case "stream_event":
                guard let inner = event["event"] as? [String: Any] else { continue }
                switch inner["type"] as? String {
                case "message_start":
                    currentMessage = (inner["message"] as? [String: Any])?["id"] as? String ?? UUID().uuidString
                case "content_block_start":
                    let block = inner["content_block"] as? [String: Any] ?? [:]
                    let index = inner["index"] as? Int ?? 0
                    if block["type"] as? String == "tool_use", let id = block["id"] as? String, let name = block["name"] as? String {
                        tools[id] = (name, [:])
                        partialInputs[index] = (id, name, "", [:])
                        await onEvent(.toolStarted(key: id, label: ClaudeCodeTools.label(name, [:], directory: directory, mcpNames: names)))
                        await onEvent(.toolCall(key: id, name: name, input: [:]))
                    } else if block["type"] as? String == "thinking" {
                        thinking = ""
                    } else if block["type"] as? String == "text" {
                        streamedMessages.insert(currentMessage)
                        _ = index
                    }
                case "content_block_delta":
                    let delta = inner["delta"] as? [String: Any] ?? [:]
                    if delta["type"] as? String == "text_delta", let text = delta["text"] as? String {
                        await onEvent(.text(key: "\(currentMessage)-\(inner["index"] as? Int ?? 0)", delta: text))
                    } else if delta["type"] as? String == "thinking_delta", let text = delta["thinking"] as? String {
                        thinking += text
                        await onEvent(.reasoning(thinking))
                    } else if delta["type"] as? String == "input_json_delta", let json = delta["partial_json"] as? String,
                              let index = inner["index"] as? Int, var partial = partialInputs[index] {
                        // The file or description arrives before the whole input: the headline can name it now.
                        partial.json += json
                        let fields = ClaudeCodeTools.headlineFields(inPartialJSON: partial.json)
                        if fields.count > partial.sent.count {
                            partial.sent = fields
                            await onEvent(.toolCall(key: partial.id, name: partial.name, input: fields))
                        }
                        partialInputs[index] = partial
                    }
                default:
                    break
                }
            case "assistant":
                // Complete messages: tool inputs, and text if it wasn't streamed.
                guard let message = event["message"] as? [String: Any],
                      let content = message["content"] as? [[String: Any]] else { continue }
                let messageID = message["id"] as? String ?? UUID().uuidString
                for (index, block) in content.enumerated() {
                    switch block["type"] as? String {
                    case "tool_use":
                        guard let id = block["id"] as? String, let name = block["name"] as? String else { continue }
                        let input = block["input"] as? [String: Any] ?? [:]
                        if tools[id] == nil { await onEvent(.toolStarted(key: id, label: ClaudeCodeTools.label(name, input, directory: directory, mcpNames: names))) }
                        tools[id] = (name, input)
                        await onEvent(.toolCall(key: id, name: name, input: input))
                        // The input is complete before the tool runs.
                        if ["Write", "Edit", "MultiEdit"].contains(name), let file = ClaudeCodeTools.file(name, input, directory: directory) {
                            await onEvent(.willModify(file))
                        }
                        await onEvent(.toolUpdated(key: id, label: ClaudeCodeTools.label(name, input, directory: directory, mcpNames: names),
                                                   url: ClaudeCodeTools.file(name, input, directory: directory)))
                    case "text":
                        if !streamedMessages.contains(messageID), let text = block["text"] as? String {
                            await onEvent(.fullText(key: "\(messageID)-\(index)", text: text))
                        }
                    default:
                        break
                    }
                }
            case "user":
                guard let content = (event["message"] as? [String: Any])?["content"] as? [[String: Any]] else { continue }
                for block in content where block["type"] as? String == "tool_result" {
                    guard let id = block["tool_use_id"] as? String else { continue }
                    let name = tools[id]?.name ?? ""
                    let failed = block["is_error"] as? Bool == true
                    // A command the sandbox stopped: offer to allow it and retry
                    // (also when the command still exited 0, e.g. `curl … | head`).
                    if name == "Bash" {
                        let command = tools[id]?.input["command"] as? String
                        for ask in PermissionRules.blocked(inToolResult: AgentPermissionText.text(block["content"]), failed: failed,
                                                           command: command, scope: scope) {
                            await onEvent(.blocked(ask))
                        }
                    }
                    if name.hasPrefix("mcp__\(NoteTableTools.serverKey)__"), !failed,
                       let summary = NoteTableTools.summary(fromResultContent: block["content"]) {
                        await onEvent(.toolUpdated(key: id, label: summary, url: nil))
                    }
                    if !failed, name.hasPrefix("mcp__") {
                        // Window tools show only the frames they return, not paths in their JSON.
                        let content = AgentWindowTools.isWindowTool(name: name)
                            ? AgentWindowTools.transcriptContent(block["content"]) : block["content"]
                        let media = AgentMediaParser.references(inToolResult: content, directory: directory,
                                                                cache: AgentMediaLoader.directory)
                        if !media.isEmpty { await onEvent(.toolMedia(key: id, media: media)) }
                    }
                    await onEvent(.toolFinished(key: id, failed: failed, changedFiles: ClaudeCodeTools.mayChangeFiles(name)))
                }
            case "result":
                gotResult = true
                if let id = event["session_id"] as? String { await onEvent(.session(id)) }
                // Denials that never reached a card (a rule or mode Claude Code
                // applies itself) are still shown: never silent.
                let asked = await answered()
                for denial in event["permission_denials"] as? [[String: Any]] ?? [] {
                    guard let tool = denial["tool_name"] as? String, !asked.contains(denial["tool_use_id"] as? String ?? "") else { continue }
                    await onEvent(.blocked(PermissionRules.denied(tool: tool, input: denial["tool_input"] as? [String: Any] ?? [:], root: directory)))
                }
                if event["is_error"] as? Bool == true || (event["subtype"] as? String ?? "success") != "success" {
                    let message = event["result"] as? String ?? (event["errors"] as? [String])?.joined(separator: "\n")
                    await onEvent(.failure(message ?? "Claude Code stopped with an error."))
                }
            default:
                break
            }
        }
        return gotResult
    }

    /// The command line, and the environment holding MCP secrets that the
    /// `--mcp-config` JSON names as `${VAR}`.
    /// With `scripting`, Bash runs in Claude Code's OS sandbox (see
    /// `AgentScripting`), configured by `--settings` for this run only.
    /// With `permissions`, anything that would prompt goes to Catalog's
    /// permission handler (`--permission-prompt-tool`), which shows it as a
    /// card; the agent may call `request_access`; granted folders and hosts
    /// are passed in from the start (see `AgentPermissionRun`).
    static func arguments(model: String, sessionID: String?, extraDirectory: URL?, systemPrompt: String = AgentCLIPrompt.instructions,
                          mcp: MCPLaunch, scripting: AgentScripting.Plan? = nil,
                          directory: URL? = nil, permissions: AgentPermissionLaunch? = nil) -> (arguments: [String], environment: [String: String]) {
        // Without the permission handler, tools that would prompt are denied unless allowed here.
        var allowed = ["WebSearch", "WebFetch"]
        // "Only risky actions" with the sandbox: every file change and command
        // reaches Catalog's handler (which allows all but the risky ones), so
        // Claude Code mustn't pre-approve edits or commands itself.
        let quiet = scripting != nil && permissions?.quiet == true
        var arguments = ["-p", "--output-format", "stream-json", "--verbose", "--include-partial-messages",
                         "--permission-mode", quiet ? "default" : "acceptEdits", "--model", model]
        var environment: [String: String] = [:]
        var mcp = mcp
        if let permissions {
            mcp.servers.removeAll { $0.key == permissions.server.key }
            mcp.servers.append(permissions.server)
        }
        if !mcp.isEmpty {
            let claude = mcp.claudeCode()
            arguments += ["--mcp-config", claude.config]
            // Only request_access is pre-approved; the handler isn't a tool to call.
            allowed += claude.allowedTools.map { $0 == "mcp__" + AgentPermissionRun.serverKey ? AgentPermissionRun.accessTool : $0 }
            environment = claude.environment
        }
        if permissions != nil { arguments += ["--permission-prompt-tool", AgentPermissionRun.promptTool] }
        if let scripting {
            arguments += ["--settings", AgentScripting.claudeSettings(scripting, directory: directory ?? scripting.scratch,
                                                                      domains: permissions?.domains ?? [], quiet: quiet,
                                                                      readable: permissions?.readFolders ?? []),
                          "--add-dir", scripting.scratch.path]
        }
        for folder in permissions?.writeFolders ?? [] { arguments += ["--add-dir", folder] }
        // `--allowedTools` takes every value up to the next flag, so a flag
        // always follows it; nothing positional may.
        arguments += ["--allowedTools", allowed.joined(separator: ","),
                      "--append-system-prompt", systemPrompt]
        if let sessionID { arguments += ["--resume", sessionID] }
        if let extraDirectory { arguments += ["--add-dir", extraDirectory.path] }
        return (arguments, environment)
    }

    private static func explain(_ stderr: String, status: Int32) -> String {
        if stderr.localizedCaseInsensitiveContains("login") || stderr.localizedCaseInsensitiveContains("auth") {
            return "Claude Code isn’t signed in. Choose Sign In to Claude… from the model menu."
        }
        return stderr.isEmpty ? "Claude Code exited with status \(status)." : String(stderr.suffix(600))
    }
}

/// How Claude Code's tools read in the transcript.
enum ClaudeCodeTools {
    static func label(_ name: String, _ input: [String: Any], directory: URL, mcpNames: [String: String] = [:]) -> String {
        if name.hasPrefix("mcp__") {
            let parts = name.dropFirst(5).components(separatedBy: "__")
            let server = parts.first ?? ""
            return MCPToolLabel.label(server: mcpNames[server] ?? server, tool: parts.dropFirst().joined(separator: "__"), input: input)
        }
        let path = (input["file_path"] as? String ?? input["path"] as? String ?? input["notebook_path"] as? String)
            .map { AgentCLIPaths.display($0, root: directory) }
        switch name {
        case "Read": return "Reading " + (path ?? "a file")
        case "Write": return "Writing " + (path ?? "a file")
        case "Edit", "MultiEdit", "NotebookEdit": return "Editing " + (path ?? "a file")
        case "Bash": return "Running " + AgentCLIPaths.command(input["command"] as? String ?? "a command")
        case "Glob": return "Finding " + (input["pattern"] as? String ?? "files")
        case "Grep": return "Searching for “\(input["pattern"] as? String ?? "")”"
        case "WebFetch": return "Fetching " + ((input["url"] as? String).flatMap { URL(string: $0)?.host() } ?? "a page")
        case "WebSearch": return "Searching the web for “\(input["query"] as? String ?? "")”"
        case "TodoWrite": return "Updating the plan"
        case "ToolSearch": return "Loading tools"
        case "Task", "Agent": return "Running a subagent"
        default: return name
        }
    }

    static func file(_ name: String, _ input: [String: Any], directory: URL) -> URL? {
        guard ["Read", "Write", "Edit", "MultiEdit"].contains(name), let path = input["file_path"] as? String else { return nil }
        return AgentCLIPaths.url(path, root: directory)
    }

    /// The string fields a headline uses that are already complete in a
    /// tool input still streaming as JSON (`{"file_path": "a/Hero.md", "old_str…`).
    static func headlineFields(inPartialJSON json: String) -> [String: Any] {
        let pattern = #""(file_path|path|notebook_path|description|url|command|pattern|query|title|skill)"\s*:\s*"((?:[^"\\]|\\.)*)""#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [:] }
        var fields: [String: Any] = [:]
        for match in regex.matches(in: json, range: NSRange(json.startIndex..., in: json)) {
            guard let key = Range(match.range(at: 1), in: json), let value = Range(match.range(at: 2), in: json) else { continue }
            // Unescape through JSON itself.
            let literal = "\"" + json[value] + "\""
            if let decoded = try? JSONSerialization.jsonObject(with: Data(literal.utf8), options: .fragmentsAllowed) as? String {
                fields[String(json[key])] = decoded
            }
        }
        return fields
    }

    static func mayChangeFiles(_ name: String) -> Bool {
        ["Write", "Edit", "MultiEdit", "NotebookEdit", "Bash", "Task", "Agent"].contains(name)
    }
}

// MARK: - Codex

/// Runs Codex headless (`codex exec --json`), signed in with the user's
/// ChatGPT subscription, sandboxed to the working directory.
enum CodexRunner {
    static func run(prompt: String, model: String, sessionID: String?, directory: URL, extraDirectory: URL?,
                    images: [URL], mcp: MCPLaunch = .empty, scripting: AgentScripting.Plan? = nil,
                    permissions: AgentPermissionLaunch? = nil,
                    onEvent: @MainActor (AgentStreamEvent) -> Void) async throws {
        guard let codex = ShellEnvironment.executable("codex") else {
            throw AssistantError.api("Codex isn’t installed. Install it, then sign in from the model menu.")
        }
        let (arguments, environment) = arguments(model: model, sessionID: sessionID, directory: directory, extraDirectory: extraDirectory,
                                                 images: images, mcp: mcp, scripting: scripting, permissions: permissions)
        let process = CLIProcess(codex, arguments, directory: directory, input: prompt, adding: environment)
        let names = mcp.displayNames
        var failed = false
        do {
            for try await line in try process.lines() {
                try Task.checkCancellation()
                guard let data = line.data(using: .utf8),
                      let event = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                switch event["type"] as? String {
                case "thread.started":
                    if let id = event["thread_id"] as? String { await onEvent(.session(id)) }
                case "item.started", "item.updated", "item.completed":
                    guard let item = event["item"] as? [String: Any], let id = item["id"] as? String else { continue }
                    await handle(item: item, id: id, scope: permissions?.scope, completed: event["type"] as? String == "item.completed",
                                 directory: directory, mcpNames: names, onEvent: onEvent)
                case "turn.failed", "error":
                    let raw = (event["error"] as? [String: Any])?["message"] as? String ?? event["message"] as? String ?? "Codex ran into an error."
                    if !failed { await onEvent(.failure(explain(raw))) }
                    failed = true
                default:
                    break
                }
            }
        } catch {
            process.terminate()
            throw error
        }
        let status = await process.exitStatus()
        if status != 0, !failed, !Task.isCancelled {
            let stderr = process.errorOutput
            throw AssistantError.api(stderr.localizedCaseInsensitiveContains("login")
                ? "Codex isn’t signed in. Choose Sign In to Codex… from the model menu."
                : (stderr.isEmpty ? "Codex exited with status \(status)." : String(stderr.suffix(600))))
        }
    }

    /// The command line and the environment holding MCP secrets. Codex
    /// always runs in its workspace-write sandbox; with `scripting`, also
    /// with approvals off, no network, `/tmp` and `$TMPDIR` excluded and the
    /// scratch folder writable (see `AgentScripting`).
    /// `codex exec` can't ask anyone, so `permissions` only adds
    /// `request_access` and the grants made so far: folders as writable roots,
    /// and (any host granted) the network, which Codex can't limit to a host.
    static func arguments(model: String, sessionID: String?, directory: URL, extraDirectory: URL?, images: [URL] = [],
                          mcp: MCPLaunch, scripting: AgentScripting.Plan? = nil,
                          permissions: AgentPermissionLaunch? = nil) -> (arguments: [String], environment: [String: String]) {
        var arguments = ["exec"]
        let granted = permissions?.writeFolders ?? []
        let network = !(permissions?.domains.isEmpty ?? true)
        if let sessionID {
            // `resume` takes no --sandbox or --cd; the config override and
            // the process's directory stand in for them.
            arguments += ["resume", sessionID, "-c", "sandbox_mode=\"workspace-write\""]
            if scripting == nil, !granted.isEmpty {
                arguments += ["-c", "sandbox_workspace_write.writable_roots=[" + granted.map(MCPLaunch.toml).joined(separator: ",") + "]"]
            }
        } else {
            arguments += ["--sandbox", "workspace-write", "--cd", directory.path]
            if let extraDirectory { arguments += ["--add-dir", extraDirectory.path] }
            if let scripting { arguments += ["--add-dir", scripting.scratch.path] }
            for folder in granted { arguments += ["--add-dir", folder] }
        }
        if let scripting {
            arguments += AgentScripting.codexArguments(scripting, resuming: sessionID != nil, writable: granted, network: network)
        } else if network {
            arguments += ["-c", "sandbox_workspace_write.network_access=true"]
        }
        arguments += ["--json", "--skip-git-repo-check", "-m", model]
        var mcp = mcp
        if let permissions {
            mcp.servers.removeAll { $0.key == permissions.server.key }
            mcp.servers.append(permissions.server)
        }
        let servers = mcp.codex()
        arguments += servers.arguments
        for image in images { arguments += ["-i", image.path] }
        arguments.append("-")
        return (arguments, servers.environment)
    }

    @MainActor
    private static func handle(item: [String: Any], id: String, scope: PermissionScope? = nil, completed: Bool, directory: URL,
                               mcpNames: [String: String] = [:], onEvent: @MainActor (AgentStreamEvent) -> Void) {
        switch item["type"] as? String {
        case "agent_message":
            if let text = item["text"] as? String, !text.isEmpty {
                onEvent(.fullText(key: id, text: text))
                // `--json` doesn't list every command Codex ran; a refused
                // write it reports in its reply still gets a card.
                if completed {
                    for ask in PermissionRules.blocked(inOutput: text, scope: scope) where ask.tool == "folder" { onEvent(.blocked(ask)) }
                }
            }
        case "command_execution":
            let command = AgentCLIPaths.unwrapShell(item["command"] as? String ?? "")
            let label = "Running " + AgentCLIPaths.command(command)
            onEvent(.toolStarted(key: id, label: label))
            onEvent(.toolCall(key: id, name: "command_execution", input: ["command": command]))
            if completed {
                let exit = item["exit_code"] as? Int ?? 0
                let failed = exit != 0 || item["status"] as? String == "failed"
                // Codex can't ask: what its sandbox stopped becomes a card.
                if failed {
                    for ask in PermissionRules.blocked(inOutput: item["aggregated_output"] as? String ?? "", command: command, scope: scope) { onEvent(.blocked(ask)) }
                }
                onEvent(.toolFinished(key: id, failed: failed, changedFiles: true))
            }
        case "file_change":
            let changes = item["changes"] as? [[String: Any]] ?? []
            let paths = changes.compactMap { $0["path"] as? String }
            let label = "Editing " + (paths.isEmpty ? "files" : paths.map { AgentCLIPaths.display($0, root: directory) }.joined(separator: ", "))
            onEvent(.toolStarted(key: id, label: label))
            onEvent(.toolCall(key: id, name: "file_change", input: ["paths": paths]))
            onEvent(.toolUpdated(key: id, label: label, url: paths.first.flatMap { AgentCLIPaths.url($0, root: directory) }))
            if completed { onEvent(.toolFinished(key: id, failed: item["status"] as? String == "failed", changedFiles: true)) }
        case "web_search":
            let label = "Searching the web for “\(item["query"] as? String ?? "")”"
            onEvent(.toolStarted(key: id, label: label))
            onEvent(.toolCall(key: id, name: "web_search", input: ["query": item["query"] as? String ?? ""]))
            if completed { onEvent(.toolFinished(key: id, failed: false, changedFiles: false)) }
        case "mcp_tool_call":
            let server = item["server"] as? String ?? ""
            let label = MCPToolLabel.label(server: mcpNames[server] ?? server, tool: item["tool"] as? String ?? "",
                                           input: item["arguments"] as? [String: Any] ?? [:])
            onEvent(.toolStarted(key: id, label: label))
            onEvent(.toolCall(key: id, name: "mcp__\(server)__\(item["tool"] as? String ?? "")",
                              input: item["arguments"] as? [String: Any] ?? [:]))
            if completed {
                let failed = item["status"] as? String == "failed"
                if !failed, server == NoteTableTools.serverKey, let result = item["result"] as? [String: Any],
                   let summary = NoteTableTools.summary(fromResultContent: result["content"]) {
                    onEvent(.toolUpdated(key: id, label: summary, url: nil))
                }
                if !failed, let result = item["result"] as? [String: Any] {
                    // The editor's tools show only the frames they return, not paths in their JSON.
                    let editor = AgentWindowTools.isWindowTool(server: server)
                    var media = AgentMediaParser.references(inToolResult: editor ? AgentWindowTools.transcriptContent(result["content"]) : result["content"],
                                                            directory: directory, cache: AgentMediaLoader.directory)
                    if !editor, let structured = result["structured_content"], !(structured is NSNull) {
                        media += AgentMediaParser.references(inToolResult: structured, directory: directory, cache: AgentMediaLoader.directory)
                            .filter { !media.contains($0) }
                    }
                    if !media.isEmpty { onEvent(.toolMedia(key: id, media: media)) }
                }
                onEvent(.toolFinished(key: id, failed: failed, changedFiles: true))
            }
        case "reasoning":
            // Only the details popover shows it.
            if let text = item["text"] as? String, !text.isEmpty { onEvent(.reasoning(text)) }
        default:
            // Plans and configuration warnings stay out of the transcript.
            break
        }
    }

    private static func explain(_ raw: String) -> String {
        // API errors arrive as JSON inside the message.
        if let data = raw.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let message = (json["error"] as? [String: Any])?["message"] as? String {
            return message
        }
        return raw
    }
}

/// How an MCP tool call reads in the transcript: "Using Krea · generate
/// “a red fox at dawn”", past tense once it's done.
enum MCPToolLabel {
    static func label(server: String, tool: String, input: [String: Any]) -> String {
        if server == EditorAgentTools.displayName, let label = EditorAgentTools.label(tool: tool, input: input) { return label }
        if server == NoteTableTools.displayName, let label = NoteTableTools.label(tool: tool, input: input) { return label }
        let action = tool.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        var label = "Using \(server.isEmpty ? "a tool" : server)" + (action.isEmpty ? "" : " · " + action)
        if let prompt = (input["prompt"] ?? input["query"] ?? input["text"]) as? String, !prompt.isEmpty {
            let line = prompt.split(separator: "\n").first.map(String.init) ?? prompt
            label += " “" + (line.count > 48 ? String(line.prefix(48)) + "…" : line) + "”"
        }
        return label
    }
}

enum AgentCLIPaths {
    static func url(_ path: String, root: URL) -> URL {
        path.hasPrefix("/") ? URL(fileURLWithPath: path) : root.appendingPathComponent(path)
    }

    static func display(_ path: String, root: URL) -> String {
        let full = url(path, root: root).standardizedFileURL.path
        let base = root.standardizedFileURL.path
        if full.hasPrefix(base + "/") { return String(full.dropFirst(base.count + 1)) }
        // Outside the working directory: the file and its folder are enough.
        let components = URL(fileURLWithPath: full).pathComponents
        return components.count > 2 ? "…/" + components.suffix(2).joined(separator: "/") : full
    }

    static func command(_ command: String) -> String {
        let line = command.split(separator: "\n").first.map(String.init) ?? command
        return "`" + (line.count > 60 ? String(line.prefix(60)) + "…" : line) + "`"
    }

    /// `/bin/zsh -lc "printf …"` → `printf …`
    static func unwrapShell(_ command: String) -> String {
        guard let match = command.range(of: #"^/bin/\w+ -l?c (["'])(.*)\1$"#, options: .regularExpression) else { return command }
        let inner = command[match]
        guard let quote = inner.firstIndex(where: { $0 == "\"" || $0 == "'" }) else { return command }
        return String(inner[inner.index(after: quote)..<inner.index(before: inner.endIndex)])
            .replacingOccurrences(of: "\\\"", with: "\"")
    }
}
