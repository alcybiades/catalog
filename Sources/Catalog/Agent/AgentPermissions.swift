import AppKit
import CryptoKit

// Visible permissions for agent runs (docs/agent-permissions.md): Claude
// Code's permission prompts and every backend's `request_access` calls
// become cards in the chat; the answers, and "Always allow" rules, reach the
// run through the app's loopback MCP server.

// MARK: - Remembered rules

/// "Always allow" rules, per folder (a run's working directory: the
/// workspace for agents) and per agent (or the plain assistant). Kept in
/// Catalog's Application Support, not in the workspace, because agents can
/// write their own folders: an agent must never be able to grant itself
/// access. Never in `~/.claude` or `~/.codex`.
@MainActor @Observable
final class AgentPermissionStore {
    static let shared = AgentPermissionStore(directory: AppState.supportDirectory.appendingPathComponent("AgentPermissions", isDirectory: true))

    /// One folder's rules: `agents` is keyed by agent id, or `assistant`.
    struct File: Codable, Equatable {
        var folder: String
        var agents: [String: [PermissionRule]]
    }

    static let assistantKey = "assistant"

    let directory: URL
    /// Bumped on every change, for views.
    private(set) var revision = 0
    @ObservationIgnored private var cache: [String: File] = [:]

    init(directory: URL) {
        self.directory = directory
    }

    static func key(_ folder: URL) -> String { Workspace.canonicalPath(folder) }

    private func url(for key: String) -> URL {
        let digest = SHA256.hash(data: Data(key.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }

    private func file(_ key: String) -> File {
        if let cached = cache[key] { return cached }
        let loaded = (try? Data(contentsOf: url(for: key))).flatMap { try? JSONDecoder.permissions.decode(File.self, from: $0) }
        let file = loaded?.folder == key ? loaded! : File(folder: key, agents: [:])
        cache[key] = file
        return file
    }

    private func write(_ file: File) {
        cache[file.folder] = file
        revision += 1
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if file.agents.values.allSatisfy(\.isEmpty) {
            try? FileManager.default.removeItem(at: url(for: file.folder))
        } else if let data = try? JSONEncoder.permissions.encode(file) {
            try? data.write(to: url(for: file.folder), options: .atomic)
        }
    }

    func rules(folder: URL, agent: UUID?) -> [PermissionRule] {
        file(Self.key(folder)).agents[agent?.uuidString ?? Self.assistantKey] ?? []
    }

    func add(_ rule: PermissionRule, folder: URL, agent: UUID?) {
        var file = file(Self.key(folder))
        let name = agent?.uuidString ?? Self.assistantKey
        var rules = file.agents[name] ?? []
        guard !rules.contains(rule) else { return }
        rules.append(rule)
        file.agents[name] = rules
        write(file)
    }

    func remove(_ rule: PermissionRule, folder: String, agent: String) {
        var file = file(folder)
        file.agents[agent]?.removeAll { $0 == rule }
        if file.agents[agent]?.isEmpty == true { file.agents[agent] = nil }
        write(file)
    }

    /// Every folder with rules (for Settings), read from disk.
    func all() -> [File] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder.permissions.decode(File.self, from: $0) } }
            .map { cache[$0.folder] ?? $0 }
            .filter { !$0.agents.values.allSatisfy(\.isEmpty) }
            .sorted { $0.folder < $1.folder }
    }
}

extension JSONEncoder {
    static var permissions: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    static var permissions: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Waiting for answers

/// The cards waiting for an answer, app-wide: resumes the runs blocked on
/// them, badges the Dock while any wait, and (test mode) answers them.
@MainActor
final class AgentPermissionBroker {
    static let shared = AgentPermissionBroker()

    private var waiting: [UUID: CheckedContinuation<PermissionAnswer, Never>] = [:]
    private var cancelled: Set<UUID> = []

    /// `--permission-auto allow|always|deny` (test mode only).
    static let autoAnswer: String? = {
        guard AppState.isTesting, let index = CommandLine.arguments.firstIndex(of: "--permission-auto"),
              CommandLine.arguments.indices.contains(index + 1) else { return nil }
        return CommandLine.arguments[index + 1]
    }()

    static func automatic(for ask: PermissionAsk) -> PermissionAnswer? {
        switch autoAnswer {
        case "allow": .allowOnce
        case "always": ask.suggestion.map(PermissionAnswer.always) ?? .allowOnce
        case "deny": .deny(note: "Denied by --permission-auto (test mode).")
        default: nil
        }
    }

    var pendingCount: Int { waiting.count }

    /// Waits for card `id`'s answer; cancelling the task answers deny.
    func wait(for id: UUID) async -> PermissionAnswer {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if cancelled.remove(id) != nil {
                    continuation.resume(returning: .deny(note: nil))
                    return
                }
                waiting[id] = continuation
                arrived()
            }
        } onCancel: {
            Task { @MainActor in self.resume(id, .deny(note: nil), cancelling: true) }
        }
    }

    func isWaiting(_ id: UUID) -> Bool { waiting[id] != nil }

    func resume(_ id: UUID, _ answer: PermissionAnswer, cancelling: Bool = false) {
        guard let continuation = waiting.removeValue(forKey: id) else {
            if cancelling { cancelled.insert(id) }
            return
        }
        continuation.resume(returning: answer)
        updateBadge()
    }

    private func arrived() {
        updateBadge()
        // Non-intrusive: a single bounce when Catalog is in the background.
        if !AppState.isTesting, let app = NSApp, !app.isActive { app.requestUserAttention(.informationalRequest) }
    }

    private func updateBadge() {
        guard !AppState.isTesting, let app = NSApp else { return }
        app.dockTile.badgeLabel = waiting.isEmpty ? nil : String(waiting.count)
    }
}

// MARK: - One run's permissions

/// A run's permission endpoint on the loopback server
/// (`/mcp/permissions-<uuid>`, behind the per-launch token): Claude Code's
/// `--permission-prompt-tool` (`approve`) and the agent's `request_access`.
/// Lives for one turn; the conversation shows its questions as cards.
@MainActor
final class AgentPermissionRun: MCPToolProvider {
    nonisolated static let serverKey = "catalog-permissions"
    nonisolated static let promptTool = "mcp__catalog-permissions__approve"
    nonisolated static let accessTool = "mcp__catalog-permissions__request_access"

    let id = UUID().uuidString
    /// Where rules are kept: the run's working directory.
    let folder: URL
    let agentID: UUID?
    let backend: AgentBackend
    /// Whether the CLI's shell runs sandboxed (`AgentScripting`).
    let sandboxed: Bool
    /// The run's scripting plan (scratch folder, whether the folder is writable).
    let plan: AgentScripting.Plan?
    /// Settings → "Agents ask before…", fixed for the run.
    let level: PermissionLevel
    /// Shows a card and waits for its answer.
    let ask: @MainActor (PermissionAsk) async -> PermissionAnswer
    /// Grants for this chat (the thread's), read each time.
    let chatGrants: @MainActor () -> [PermissionRule]
    /// Records a grant for this chat; `nextTurn` when only the next turn can use it.
    let grant: @MainActor (PermissionRule, _ nextTurn: Bool) -> Void
    /// Claude Code's tool_use ids that reached a card or a rule here.
    private(set) var answered: Set<String> = []
    private var registered = false

    init(folder: URL, agentID: UUID?, backend: AgentBackend, sandboxed: Bool, plan: AgentScripting.Plan? = nil,
         level: PermissionLevel = AgentScripting.level,
         ask: @escaping @MainActor (PermissionAsk) async -> PermissionAnswer,
         chatGrants: @escaping @MainActor () -> [PermissionRule],
         grant: @escaping @MainActor (PermissionRule, Bool) -> Void) {
        self.folder = folder.standardizedFileURL
        self.agentID = agentID
        self.backend = backend
        self.sandboxed = sandboxed
        self.plan = plan
        self.level = level
        self.ask = ask
        self.chatGrants = chatGrants
        self.grant = grant
    }

    /// Remembered rules plus this chat's grants.
    var rules: [PermissionRule] {
        AgentPermissionStore.shared.rules(folder: folder, agent: agentID) + chatGrants()
    }

    /// Claude Code with the sandbox at "Only risky actions": every Bash
    /// command and file change comes to `approve` (`--permission-mode
    /// default`, no `autoAllowBashIfSandboxed`), which allows all but the
    /// risky ones. Otherwise the CLI pre-approves as before.
    var quiet: Bool {
        guard case .claudeCode = backend else { return false }
        return level == .risky && sandboxed
    }

    /// What the policy knows about this run (docs/agent-permissions.md).
    var scope: PermissionScope {
        let rules = rules
        var hosts = domains
        if backend.isCodex {
            // Codex's sandbox has the network on or off, not per host.
            hosts = hosts.isEmpty ? [] : ["*"]
        } else if level == .risky {
            hosts = PermissionRules.defaultHosts + hosts
        }
        return PermissionScope(root: folder, scratch: plan?.scratch, rootWritable: !(plan?.denyWorkingDirectory ?? false),
                               granted: rules.filter { $0.kind == .folder }, sandboxed: sandboxed && !backend.isCodex, level: level,
                               protected: AgentScripting.protectedPaths, hosts: hosts)
    }

    /// The command-line half: endpoint, grants, and how quiet the run is.
    func launch(_ server: MCPResolvedServer) -> AgentPermissionLaunch {
        AgentPermissionLaunch(server: server, writeFolders: writeFolders, domains: domains, quiet: quiet,
                              readFolders: rules.filter { $0.kind == .folder }.map(\.value), scope: scope)
    }

    /// Folders the CLI should get with write access from the start (`--add-dir`).
    var writeFolders: [String] {
        var seen = Set<String>()
        return rules.filter { $0.kind == .folder && $0.write }.map(\.value).filter { seen.insert($0).inserted }
    }

    /// Hosts the sandboxed shell may reach.
    var domains: [String] {
        var seen = Set<String>()
        return rules.filter { $0.kind == .domain }.map(\.value).filter { seen.insert($0).inserted }
    }

    /// Registers on the loopback server and says how the CLIs reach it.
    func server() async throws -> MCPResolvedServer {
        if !registered {
            AgentToolServer.shared.register(self, id: "permissions-\(id)")
            registered = true
        }
        return try await AgentToolServer.shared.resolvedServer(id: "permissions-\(id)", key: Self.serverKey, name: "Catalog permissions")
    }

    func close() {
        AgentToolServer.shared.unregister(id: "permissions-\(id)")
        registered = false
    }

    // MARK: MCPToolProvider

    var mcpServerInfo: (name: String, title: String) { ("catalog-permissions", "Catalog permissions") }

    var mcpInstructions: String {
        "request_access asks the user for a folder outside your workspace and scratch folder, or a network domain."
    }

    static let accessDefinition: [String: Any] = [
        "name": "request_access",
        "description": "Ask the user for access beyond your working directory and scratch folder: a folder (read, or read-write) or a network domain. The user sees your reason and approves or denies in the chat. Call it before trying something you can't reach, instead of working around a denial.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "path": ["type": "string", "description": "An absolute folder path (or ~/…) you need."],
                "access": ["type": "string", "enum": ["read", "read-write"], "description": "For a folder: read (default) or read-write."],
                "domain": ["type": "string", "description": "A host name you need to reach, such as api.example.com."],
                "reason": ["type": "string", "description": "Why you need it, in a sentence the user will read."],
            ],
            "required": ["reason"],
            "additionalProperties": false,
        ] as [String: Any],
    ]

    static let promptDefinition: [String: Any] = [
        "name": "approve",
        "description": "Claude Code's permission prompt handler (Catalog shows the request to the user). Not for direct use.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "tool_name": ["type": "string"], "input": ["type": "object"], "tool_use_id": ["type": "string"],
            ],
            "required": ["tool_name", "input"],
        ] as [String: Any],
    ]

    /// Claude Code gets the prompt handler; Codex only `request_access`.
    var mcpTools: [[String: Any]] {
        backend.isCodex ? [Self.accessDefinition] : [Self.promptDefinition, Self.accessDefinition]
    }

    func callTool(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool) {
        switch name {
        case "approve":
            return ([["type": "text", "text": await approve(arguments)]], false)
        case "request_access":
            let outcome = await requestAccess(arguments)
            return (outcome.content, outcome.isError)
        default:
            return ([["type": "text", "text": "Unknown tool \(name)"]], true)
        }
    }

    /// Claude Code's permission prompt: a remembered rule answers at once,
    /// anything else waits for a card.
    func approve(_ arguments: [String: Any]) async -> String {
        let tool = arguments["tool_name"] as? String ?? ""
        let input = arguments["input"] as? [String: Any] ?? [:]
        if let use = arguments["tool_use_id"] as? String { answered.insert(use) }
        // The handler itself is never something the model may call.
        if tool == Self.promptTool {
            return PermissionRules.reply(.deny(note: "approve is Catalog's permission handler, not a tool to call."))
        }
        if tool == Self.accessTool { return PermissionRules.reply(.allowOnce) }
        let rules = rules
        if PermissionRules.allows(rules, tool: tool, input: input, root: folder) {
            return PermissionRules.reply(.allowOnce, addDirectory: addDirectory(for: tool, input: input, rules: rules))
        }
        var names: [String: String] = [:]
        if tool.hasPrefix("mcp__"), let server = tool.dropFirst(5).components(separatedBy: "__").first,
           let name = MCPStore.shared.displayName(forKey: server) {
            names[server] = name
        }
        // The policy: inside the folder, sandboxed, nothing risky → no card.
        guard let request = PermissionRules.decide(tool: tool, input: input, scope: scope, serverNames: names) else {
            return PermissionRules.reply(.allowOnce)
        }
        let answer = await ask(request)
        if case .always(let rule) = answer {
            AgentPermissionStore.shared.add(rule, folder: folder, agent: agentID)
            return PermissionRules.reply(answer, addDirectory: addDirectory(for: tool, input: input, rules: [rule]))
        }
        return PermissionRules.reply(answer)
    }

    /// A read-write folder rule covering a file tool's path: Claude Code adds
    /// the folder for the rest of the session, so later edits there don't ask.
    private func addDirectory(for tool: String, input: [String: Any], rules: [PermissionRule]) -> String? {
        guard PermissionRules.readTools.contains(tool) || PermissionRules.writeTools.contains(tool),
              let url = PermissionRules.path(tool: tool, input: input, root: folder) else { return nil }
        return rules.first { $0.kind == .folder && $0.write && PermissionRules.contains($0.value, url) }?.value
    }

    /// `request_access`: a card, then what now applies, said honestly per backend.
    func requestAccess(_ input: [String: Any]) async -> ToolOutcome {
        let request: PermissionAsk
        switch PermissionRules.accessAsk(input, protected: AgentScripting.protectedPaths) {
        case .failure(let error): return .failure(error.message, summary: "Asked for access")
        case .success(let made): request = made
        }
        guard let rule = request.suggestion else { return .failure("Nothing to grant.", summary: "Asked for access") }
        if rules.contains(where: { covers($0, rule) }) {
            return .text("Already granted: \(rule.label). " + applies(rule, nextTurn: false), summary: "Access already granted")
        }
        let answer = await ask(request)
        switch answer {
        case .deny(let note):
            let extra = note.flatMap { $0.isEmpty ? nil : " Their note: \($0)" } ?? ""
            return .failure("The user denied access to \(request.subject).\(extra) Carry on without it, or ask the user how to proceed.",
                            summary: "Access denied: \(request.subject)")
        case .allowOnce, .always:
            if case .always(let remembered) = answer {
                AgentPermissionStore.shared.add(remembered, folder: folder, agent: agentID)
            }
            let next = needsNextTurn(rule)
            // Also for this chat's next turns, whatever was remembered.
            grant(rule, next)
            return .text("Granted: \(rule.label). " + applies(rule, nextTurn: next), summary: "Access granted: \(request.subject)")
        }
    }

    private func covers(_ have: PermissionRule, _ want: PermissionRule) -> Bool {
        guard have.kind == want.kind else { return false }
        switch want.kind {
        case .folder: return (have.write || !want.write) && PermissionRules.contains(have.value, URL(fileURLWithPath: want.value))
        default: return have.value == want.value
        }
    }

    /// Whether the CLI can only use the grant from its next turn.
    func needsNextTurn(_ rule: PermissionRule) -> Bool {
        switch backend {
        case .claudeAPI, .apple: return false
        case .codex: return true
        case .claudeCode:
            // File tools pick folders up at once (the permission handler adds
            // them); the sandboxed shell is configured when a turn starts.
            return sandboxed && (rule.kind == .domain || rule.write)
        }
    }

    private func applies(_ rule: PermissionRule, nextTurn: Bool) -> String {
        let continuing = "End your turn now with one short line saying what you'll do with it; Catalog starts your next turn right away with the access in place."
        switch (backend, rule.kind) {
        case (.claudeAPI, .domain), (.apple, .domain):
            return "This assistant has no general network tool, so nothing changes for you here."
        case (.claudeAPI, _), (.apple, _):
            return "Your file tools can use it now."
        case (.codex, .domain):
            return "Codex's sandbox can't limit the network to one host, so your next turn gets network access. " + continuing
        case (.codex, _):
            return "Codex's sandbox takes it when your next turn starts. " + continuing
        case (.claudeCode, .domain):
            return nextTurn ? "WebFetch can reach it now; shell commands (curl…) get it when your next turn starts. If you need the shell for it: " + continuing
                : "You can reach it now."
        case (.claudeCode, _):
            if !rule.write { return "Read it with your file tools (Read, Glob, Grep) now." }
            return nextTurn ? "Your file tools (Read, Edit, Write) can use it now; shell commands can write there from your next turn. If you need the shell there: " + continuing
                : "Your file tools can use it now."
        }
    }

    /// What the system prompt says.
    static func instructions(_ backend: AgentBackend) -> String { AgentPrompt.accessInstructions(backend) }
}

// MARK: - Test-mode scripting

/// `--permission-auto allow|always|deny` answers every card (after it shows).
/// `--permission-mcp-info <file>` makes a permission endpoint for the
/// current chat's assistant thread as a run would (in the open folder),
/// writes it (`url`, `port`, `token`, `directory`, the tool names, and the
/// `claude`/`codex` arguments and environment a run would use) to `<file>`,
/// then reads `<file>.cmd` lines: `allow`, `always`, `deny [note]` answer the
/// oldest waiting card; `state` writes `<file>.state` with the cards and the
/// folder's remembered rules. `Support/PermissionMCPTest` drives it.
@MainActor enum AgentPermissionScripting {
    static let valueFlags: Set<String> = ["--permission-auto", "--permission-mcp-info", "--agent-ask"]
    private static var run: AgentPermissionRun?

    static func start(args: [String], controller: @escaping @MainActor () -> EditorWindowController?) {
        // `--agent-ask risky|everything` (test mode): Settings → "Agents ask before…".
        if AppState.isTesting, let index = args.firstIndex(of: "--agent-ask"), args.indices.contains(index + 1),
           let level = PermissionLevel(rawValue: args[index + 1]) {
            AgentScripting.level = level
        }
        guard AppState.isTesting, let index = args.firstIndex(of: "--permission-mcp-info"), args.indices.contains(index + 1) else { return }
        let info = URL(fileURLWithPath: args[index + 1])
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard let window = controller(), let context = window.agent.contextProvider?() else { return }
            await write(info, context: context)
            poll(info)
        }
    }

    private static func write(_ info: URL, context: AgentContext) async {
        let store = AgentStore.shared
        let conversation = store.current
        let thread = conversation.generic
        let directory = context.workingDirectory
        let scratch = AgentScripting.scratchParent.appendingPathComponent("permissions-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let plan: AgentScripting.Plan? = AgentScripting.isEnabled ? AgentScripting.Plan(scratch: scratch, denyWorkingDirectory: false) : nil
        let backend = AgentBackend.claudeCode(model: "haiku")
        let run = conversation.permissionRun(for: thread, folder: directory, backend: backend, sandboxed: plan != nil, plan: plan)
        self.run = run
        do {
            let server = try await run.server()
            let launch = run.launch(server)
            let prompt = [AgentCLIPrompt.instructions, AgentScripting.instructions(plan, backend: backend), AgentPrompt.accessInstructions(backend)]
                .filter { !$0.isEmpty }.joined(separator: "\n\n")
            let claude = ClaudeCodeRunner.arguments(model: "haiku", sessionID: nil, extraDirectory: nil, systemPrompt: prompt, mcp: .empty,
                                                    scripting: plan, directory: directory, permissions: launch)
            let codex = CodexRunner.arguments(model: "gpt-5", sessionID: nil, directory: directory, extraDirectory: nil, mcp: .empty,
                                              scripting: plan, permissions: launch)
            let json: [String: Any] = [
                "url": server.server.url, "port": Int(AgentToolServer.shared.port ?? 0), "token": AgentToolServer.shared.token,
                "directory": directory.path, "scratch": scratch.path, "level": AgentScripting.level.rawValue,
                "store": AgentScripting.protectedPaths[0],
                "promptTool": AgentPermissionRun.promptTool, "accessTool": AgentPermissionRun.accessTool,
                "claude": ["arguments": claude.arguments, "environment": claude.environment],
                "codex": ["arguments": codex.arguments, "environment": codex.environment],
            ]
            let data = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
            try data.write(to: info, options: .atomic)
        } catch {
            try? Data("{\"error\": \"\(error.localizedDescription)\"}".utf8).write(to: info)
        }
    }

    private static func poll(_ info: URL) {
        let command = URL(fileURLWithPath: info.path + ".cmd")
        let state = URL(fileURLWithPath: info.path + ".state")
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let text = try? String(contentsOf: command, encoding: .utf8) else { return }
                try? FileManager.default.removeItem(at: command)
                let conversation = AgentStore.shared.current
                let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let pending = conversation.items.first { $0.kind == .permission && $0.status == .running }
                if let pending, let ask = pending.permission {
                    if line == "allow" { conversation.resolvePermission(pending.id, .allowOnce) }
                    if line == "always" { conversation.resolvePermission(pending.id, ask.suggestion.map(PermissionAnswer.always) ?? .allowOnce) }
                    if line.hasPrefix("deny") {
                        let note = line.dropFirst(4).trimmingCharacters(in: .whitespaces)
                        conversation.resolvePermission(pending.id, .deny(note: note.isEmpty ? nil : note))
                    }
                }
                let cards: [[String: Any]] = conversation.items.filter { $0.kind == .permission }.map { item in
                    ["title": item.permission?.title ?? item.text, "subject": item.permission?.subject ?? "",
                     "kind": item.permission?.kind.rawValue ?? "", "status": item.status.rawValue, "detail": item.detail ?? NSNull(),
                     "always": item.permission?.suggestion?.label ?? NSNull()]
                }
                let rules = run.map { AgentPermissionStore.shared.rules(folder: $0.folder, agent: nil).map(\.label) } ?? []
                let json: [String: Any] = ["cards": cards, "rules": rules, "waiting": AgentPermissionBroker.shared.pendingCount,
                                           "level": AgentScripting.level.rawValue, "store": AgentScripting.protectedPaths[0]]
                if let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys, .prettyPrinted]) {
                    try? data.write(to: state, options: .atomic)
                }
            }
        }
    }
}

/// The Claude API's file tools (in process): a path outside the working
/// directory goes through the same cards and rules as Claude Code's.
@MainActor
final class AgentToolAccess {
    let run: AgentPermissionRun

    init(run: AgentPermissionRun) { self.run = run }

    func allow(_ url: URL, write: Bool, tool: String, input: [String: Any]) async -> Bool {
        let rules = run.rules
        if rules.contains(where: { $0.kind == .folder && (!write || $0.write) && PermissionRules.contains($0.value, url) }) { return true }
        // The same policy as the CLIs': reading outside is fine unless it's a private place.
        let scope = run.scope
        guard var ask = PermissionRules.decide(tool: write ? "Write" : "Read", input: ["file_path": url.path], scope: scope) else { return true }
        ask.tool = tool
        ask.full = PermissionRules.pretty(input)
        if !scope.quiet || write { ask.reason = "It’s outside the working directory (\(run.folder.path))." }
        let answer = await run.ask(ask)
        if case .always(let rule) = answer { AgentPermissionStore.shared.add(rule, folder: run.folder, agent: run.agentID) }
        return answer.allows
    }
}

/// A tool result's text, whether Claude Code sent a string or text blocks.
enum AgentPermissionText {
    static func text(_ content: Any?) -> String {
        if let string = content as? String { return string }
        return (content as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
    }
}

/// What a CLI's command line carries for permissions: the endpoint, and
/// the grants the run starts with.
struct AgentPermissionLaunch {
    var server: MCPResolvedServer
    /// Folders with write access (`--add-dir`, Codex writable roots).
    var writeFolders: [String]
    /// Hosts the sandboxed shell may reach.
    var domains: [String]
    /// "Only risky actions" with the sandbox: `approve` decides (see `AgentPermissionRun.quiet`).
    var quiet = false
    /// Granted folders (read or read-write), readable even inside private places.
    var readFolders: [String] = []
    /// The run's policy, for filtering blocked output.
    var scope: PermissionScope?
}
