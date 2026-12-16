import Foundation

// The pure half of agent permissions (see docs/agent-permissions.md): what a
// request is, how it reads on its card, which "Always allow" rule it offers,
// whether a remembered rule covers it, and how a blocked command shows up in
// a CLI's output. Foundation only, so `make test` runs it on its own.

/// A remembered "Always allow", for one agent (or the plain assistant) in
/// one folder. Rules are deliberately narrow: a command prefix of whole
/// words, a single host, a folder (read, or read and write), or one named
/// non-shell, non-file tool.
struct PermissionRule: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case command, domain, folder, tool }
    var kind: Kind
    /// `git status`, `example.com`, `/Users/…/Data`, `mcp__krea__generate`.
    var value: String
    /// Folders: writes too.
    var write: Bool = false
    var created: Date = Date()

    var id: String { "\(kind.rawValue)|\(value)|\(write)" }

    init(kind: Kind, value: String, write: Bool = false, created: Date = Date()) {
        self.kind = kind
        self.value = value
        self.write = write
        self.created = created
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        value = try container.decode(String.self, forKey: .value)
        write = try container.decodeIfPresent(Bool.self, forKey: .write) ?? false
        created = (try? container.decodeIfPresent(Date.self, forKey: .created)) ?? Date(timeIntervalSince1970: 0)
    }

    static func == (lhs: PermissionRule, rhs: PermissionRule) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// How the rule reads in lists and on the Always button.
    var label: String {
        switch kind {
        case .command: "Commands starting with `\(value)`"
        case .domain: "Network access to \(value)"
        case .folder: (write ? "Read and write " : "Read ") + (value as NSString).abbreviatingWithTildeInPath
        case .tool: "The tool \(value)"
        }
    }
}

/// What an agent asks for, as its card shows it. `subject` is the complete
/// command, path, URL or input: never shortened.
struct PermissionAsk: Equatable, Sendable, Codable {
    enum Kind: String, Equatable, Sendable, Codable {
        /// A CLI's permission prompt: the run waits for the answer.
        case tool
        /// The agent's `request_access` call: the run waits too.
        case access
        /// Something already failed (sandbox, Codex): allow, then retry the turn.
        case blocked
    }
    var kind: Kind
    /// The tool's name (`Bash`, `Read`, `mcp__…`, `request_access`), or what was blocked.
    var tool: String
    /// "Run a shell command".
    var title: String
    /// The exact command, path, URL or input.
    var subject: String
    /// Why it needs approval, and what the agent said it's for.
    var reason: String
    /// The whole request (pretty JSON), shown on expand.
    var full: String
    /// The "Always allow" rule offered; nil when no narrow rule is safe.
    var suggestion: PermissionRule?

    init(kind: Kind, tool: String, title: String, subject: String, reason: String, full: String, suggestion: PermissionRule?) {
        self.kind = kind
        self.tool = tool
        self.title = title
        self.subject = subject
        self.reason = reason
        self.full = full
        self.suggestion = suggestion
    }

    /// Saved chats and transcript fixtures may leave out the optional parts.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        kind = try container.decode(Kind.self, forKey: .kind)
        tool = try container.decodeIfPresent(String.self, forKey: .tool) ?? ""
        title = try container.decode(String.self, forKey: .title)
        subject = try container.decode(String.self, forKey: .subject)
        reason = try container.decodeIfPresent(String.self, forKey: .reason) ?? ""
        full = try container.decodeIfPresent(String.self, forKey: .full) ?? subject
        suggestion = try container.decodeIfPresent(PermissionRule.self, forKey: .suggestion)
    }
}

/// How the user answered a card.
enum PermissionAnswer: Equatable, Sendable {
    case allowOnce
    /// Remember `rule` for this agent in this folder.
    case always(PermissionRule)
    case deny(note: String?)

    var allows: Bool { if case .deny = self { false } else { true } }
}

enum PermissionRules {
    // MARK: Shell commands

    /// Programs that run other programs or code given as arguments, or
    /// change what the next command can do: never remembered as a prefix.
    static let neverRemembered: Set<String> = [
        "sudo", "su", "doas", "env", "xargs", "eval", "exec", "command", "builtin", "nohup", "time", "timeout", "nice",
        "sh", "bash", "zsh", "fish", "dash", "ksh", "csh", "tcsh", "source", ".", "osascript", "open",
        "python", "python3", "node", "ruby", "perl", "php", "lua", "deno", "bun", "swift", "awk", "gawk",
        "rm", "rmdir", "dd", "mkfs", "diskutil", "chmod", "chown", "chflags", "kill", "killall", "pkill",
        "launchctl", "shutdown", "reboot", "defaults", "security", "ssh", "scp", "rsync", "curl", "wget",
        "crontab", "at", "watch", "parallel", "find", "fd", "git-shell",
    ]

    /// Tools whose second word is a subcommand: `git status`, not just `git`.
    static let subcommandTools: Set<String> = [
        "git", "npm", "npx", "pnpm", "yarn", "cargo", "go", "make", "docker", "gh", "brew", "pip", "pip3", "uv",
        "xcodebuild", "xcrun", "kubectl", "bundle", "rake", "mvn", "gradle", "dotnet", "terraform", "poetry", "jj", "hg", "svn",
    ]

    /// The command's words when it is one simple command: no operators,
    /// pipes, redirects, substitutions, variables, globs, subshells, comments
    /// or leading variable assignments, so a remembered prefix can't carry
    /// another command along (`git status; rm -rf ~` never matches `git status`).
    /// Quotes are honoured; nil when anything else is there.
    static func simpleWords(_ command: String) -> [String]? {
        var words: [String] = []
        var current = ""
        var inWord = false
        var quote: Character?
        var escaped = false
        for character in command {
            if escaped {
                // A backslash-newline continues the line: still one command, but keep it simple.
                if character.isNewline { return nil }
                current.append(character); inWord = true; escaped = false
                continue
            }
            if let open = quote {
                if character == open { quote = nil; continue }
                // Double quotes still expand $ and backticks.
                if open == "\"" && (character == "$" || character == "`" || character == "\\") { return nil }
                if character.isNewline { return nil }
                current.append(character)
                continue
            }
            switch character {
            case "'", "\"":
                quote = character; inWord = true
            case "\\":
                escaped = true
            case " ", "\t":
                if inWord { words.append(current); current = ""; inWord = false }
            case ";", "&", "|", "<", ">", "(", ")", "$", "`", "{", "}", "*", "?", "[", "]", "~", "!", "#", "\n", "\r":
                return nil
            default:
                if character.isNewline || character.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return nil }
                current.append(character); inWord = true
            }
        }
        if quote != nil || escaped { return nil }
        if inWord { words.append(current) }
        guard let first = words.first, !first.isEmpty, !first.contains("=") else { return nil }
        return words
    }

    /// The prefix "Always allow" remembers for a command, or nil when only
    /// "Allow once" is safe.
    static func commandPrefix(_ command: String) -> String? {
        guard let words = simpleWords(command) else { return nil }
        let program = words[0]
        let name = (program as NSString).lastPathComponent
        guard !neverRemembered.contains(name) else { return nil }
        if subcommandTools.contains(name) {
            guard words.count >= 2, !words[1].hasPrefix("-"), !words[1].isEmpty else { return nil }
            return words[0] + " " + words[1]
        }
        return program
    }

    /// Whether a remembered prefix covers `command`: a simple command whose
    /// first words are exactly the prefix's.
    static func command(_ command: String, matches prefix: String) -> Bool {
        guard let words = simpleWords(command), let ruleWords = simpleWords(prefix), words.count >= ruleWords.count else { return false }
        guard Array(words.prefix(ruleWords.count)) == ruleWords else { return false }
        let name = (words[0] as NSString).lastPathComponent
        if neverRemembered.contains(name) { return false }
        // git aliases (`!…`) and config overrides can run anything.
        if name == "git", words.dropFirst().contains(where: { $0 == "-c" || $0.hasPrefix("--exec-path") || $0.hasPrefix("--upload-pack") || $0.hasPrefix("--config") }) {
            return false
        }
        return true
    }

    // MARK: Paths and hosts

    static let readTools: Set<String> = ["Read", "Glob", "Grep", "LS", "NotebookRead"]
    static let writeTools: Set<String> = ["Edit", "Write", "MultiEdit", "NotebookEdit"]

    /// The path a file tool acts on.
    static func path(tool: String, input: [String: Any], root: URL?) -> URL? {
        guard readTools.contains(tool) || writeTools.contains(tool) else { return nil }
        guard let raw = (input["file_path"] ?? input["notebook_path"] ?? input["path"]) as? String, !raw.isEmpty else {
            return nil
        }
        let expanded = (raw as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        return root.map { $0.appendingPathComponent(expanded).standardizedFileURL }
    }

    /// Whether `url` is `folder` or inside it, symlinks resolved on both.
    static func contains(_ folder: String, _ url: URL) -> Bool {
        let base = resolved(URL(fileURLWithPath: folder)).pathComponents
        let target = resolved(url).pathComponents
        guard base.count > 1 else { return false } // never "/" itself
        return target.starts(with: base)
    }

    /// `url` with symlinks resolved in its longest existing part (a file
    /// about to be written doesn't exist yet, but its folder may be a link).
    static func resolved(_ url: URL) -> URL {
        var existing = url.standardizedFileURL
        var rest: [String] = []
        while true {
            if let real = realpath(existing.path, nil) {
                defer { free(real) }
                return rest.reduce(URL(fileURLWithPath: String(cString: real))) { $0.appendingPathComponent($1) }
            }
            guard existing.pathComponents.count > 1 else { return url.standardizedFileURL }
            rest.insert(existing.lastPathComponent, at: 0)
            existing = existing.deletingLastPathComponent()
        }
    }

    /// A URL's host, lowercased, for domain rules.
    static func host(_ string: String) -> String? {
        URL(string: string.trimmingCharacters(in: .whitespacesAndNewlines))?.host()?.lowercased()
    }

    /// A plausible host name for `request_access` (letters, digits, dots, hyphens; at least one dot).
    static func isDomain(_ value: String) -> Bool {
        value.count <= 253 && value.contains(".") && value.range(of: #"^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$"#, options: .regularExpression) != nil
    }

    // MARK: Matching

    /// Whether any rule covers this tool call.
    static func allows(_ rules: [PermissionRule], tool: String, input: [String: Any], root: URL?) -> Bool {
        rules.contains { covers($0, tool: tool, input: input, root: root) }
    }

    static func covers(_ rule: PermissionRule, tool: String, input: [String: Any], root: URL?) -> Bool {
        switch rule.kind {
        case .command:
            guard tool == "Bash", let command = input["command"] as? String else { return false }
            return Self.command(command, matches: rule.value)
        case .domain:
            guard tool == "WebFetch", let url = input["url"] as? String, let host = host(url) else { return false }
            return host == rule.value.lowercased()
        case .folder:
            guard let url = path(tool: tool, input: input, root: root) else { return false }
            if writeTools.contains(tool) && !rule.write { return false }
            return contains(rule.value, url)
        case .tool:
            // Shell and file tools only ever get the narrow rules above.
            guard tool != "Bash", !readTools.contains(tool), !writeTools.contains(tool), tool != "WebFetch" else { return false }
            return tool == rule.value
        }
    }

    /// The rule "Always allow" offers for a call, or nil.
    static func suggestion(tool: String, input: [String: Any], root: URL?) -> PermissionRule? {
        switch tool {
        case "Bash":
            return (input["command"] as? String).flatMap(commandPrefix).map { PermissionRule(kind: .command, value: $0) }
        case "WebFetch":
            return (input["url"] as? String).flatMap(host).map { PermissionRule(kind: .domain, value: $0) }
        case _ where readTools.contains(tool) || writeTools.contains(tool):
            guard let url = path(tool: tool, input: input, root: root) else { return nil }
            // A file means its folder; a Glob/Grep path is already a folder.
            var isFolder: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder)
            let folder = (exists && isFolder.boolValue) || ["Glob", "Grep", "LS"].contains(tool) ? url : url.deletingLastPathComponent()
            guard folder.pathComponents.count > 2 else { return nil } // not "/" or "/Users"
            return PermissionRule(kind: .folder, value: folder.path, write: writeTools.contains(tool))
        case "Task", "Agent", "AskUserQuestion", "ExitPlanMode":
            return nil
        default:
            return tool.hasPrefix("mcp__") || !tool.isEmpty ? PermissionRule(kind: .tool, value: tool) : nil
        }
    }

    // MARK: Cards

    /// How a CLI's permission request reads on its card: one line saying
    /// what and why; the exact command or path is the subject, shown behind
    /// a disclosure.
    static func ask(tool: String, input: [String: Any], root: URL?, serverNames: [String: String] = [:]) -> PermissionAsk {
        let full = pretty(input)
        let said = (input["description"] as? String).map { " The agent says: “\($0)”." } ?? ""
        let suggestion = suggestion(tool: tool, input: input, root: root)
        switch tool {
        case "Bash":
            let command = input["command"] as? String ?? ""
            let why = simpleWords(command) == nil
                ? "It has operators, redirects or substitutions, so Catalog can’t tell what it does."
                : "Only read-only commands run without asking at this setting."
            return PermissionAsk(kind: .tool, tool: tool, title: "Wants to run " + headline(command), subject: command, reason: why + said,
                                 full: full, suggestion: suggestion)
        case "WebFetch":
            let url = input["url"] as? String ?? full
            return PermissionAsk(kind: .tool, tool: tool, title: "Wants to fetch " + (host(url) ?? "a web page"), subject: url,
                                 reason: "Web access isn’t pre-approved for this agent." + said, full: full, suggestion: suggestion)
        case _ where readTools.contains(tool) || writeTools.contains(tool):
            let url = Self.path(tool: tool, input: input, root: root)
            let write = writeTools.contains(tool)
            let shown = url.map { display($0) } ?? "a file"
            return PermissionAsk(kind: .tool, tool: tool, title: (write ? "Wants to change " : "Wants to read ") + shown,
                                 subject: url?.path ?? full, reason: "It’s outside this agent’s folder and scratch folder." + said,
                                 full: full, suggestion: suggestion)
        default:
            var title = "Wants to use \(tool)"
            if tool.hasPrefix("mcp__") {
                let parts = tool.dropFirst(5).components(separatedBy: "__")
                let server = parts.first ?? ""
                title = "Wants to use \(serverNames[server] ?? server) · \(parts.dropFirst().joined(separator: "__"))"
            }
            return PermissionAsk(kind: .tool, tool: tool, title: title, subject: full,
                                 reason: "This tool isn’t pre-approved." + said, full: full, suggestion: suggestion)
        }
    }

    /// A command's first line, short enough for a card's one-line title.
    static func headline(_ command: String) -> String {
        let line = command.split(separator: "\n").first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        if line.isEmpty { return "a shell command" }
        let short = line.count > 56 ? String(line.prefix(56)) + "…" : line
        return short + (command.contains("\n") && line.count <= 56 ? " …" : "")
    }

    /// A path for a card's title: `~/…` in the home folder.
    static func display(_ url: URL) -> String {
        (url.path as NSString).abbreviatingWithTildeInPath
    }

    /// `request_access`'s card, or why the request is malformed.
    static func accessAsk(_ input: [String: Any], protected: [String] = []) -> Result<PermissionAsk, AccessError> {
        let reason = (input["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !reason.isEmpty else { return .failure(AccessError("Say why in \"reason\".")) }
        let full = pretty(input)
        if let raw = (input["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return .failure(AccessError("\"path\" must be absolute (or start with ~).")) }
            let folder = URL(fileURLWithPath: expanded).standardizedFileURL
            guard folder.pathComponents.count > 2 else { return .failure(AccessError("Ask for a specific folder, not \(folder.path).")) }
            // Catalog's own permission store is never granted: an agent could allow itself anything.
            let target = resolved(folder).pathComponents
            if protected.contains(where: { contains($0, folder) || resolved(URL(fileURLWithPath: $0)).pathComponents.starts(with: target) }) {
                return .failure(AccessError("\(folder.path) holds Catalog’s permission settings; agents can’t be given access to it."))
            }
            let write = (input["access"] as? String ?? "read") == "read-write"
            return .success(PermissionAsk(kind: .access, tool: "request_access",
                                          title: (write ? "Wants to read and change " : "Wants to read ") + display(folder),
                                          subject: folder.path, reason: "The agent says: “\(reason)”", full: full,
                                          suggestion: PermissionRule(kind: .folder, value: folder.path, write: write)))
        }
        if let raw = (input["domain"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            let domain = host(raw) ?? raw
            guard isDomain(domain) else { return .failure(AccessError("\"domain\" must be a host name such as example.com.")) }
            return .success(PermissionAsk(kind: .access, tool: "request_access", title: "Wants to reach \(domain)",
                                          subject: domain, reason: "The agent says: “\(reason)”", full: full,
                                          suggestion: PermissionRule(kind: .domain, value: domain)))
        }
        return .failure(AccessError("Give a folder \"path\" or a network \"domain\"."))
    }

    struct AccessError: Error, Equatable {
        let message: String
        init(_ message: String) { self.message = message }
    }

    static func pretty(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return String(describing: value) }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Claude Code's answers

    /// The permission prompt tool's reply text: `{"behavior": "allow"}` (with
    /// `updatedPermissions` adding a folder for the rest of the session when a
    /// read-write folder grant covers it), or a deny with a message.
    static func reply(_ answer: PermissionAnswer, addDirectory: String? = nil) -> String {
        var object: [String: Any]
        switch answer {
        case .allowOnce, .always:
            object = ["behavior": "allow"]
            if let addDirectory {
                object["updatedPermissions"] = [["type": "addDirectories", "directories": [addDirectory], "destination": "session"]]
            }
        case .deny(let note):
            var message = "The user denied this in Catalog."
            if let note, !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { message += " Their note: \(note)" }
            message += " Don't retry it as is; if you still need it, explain why or call request_access."
            object = ["behavior": "deny", "message": message]
        }
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: Blocked output

    /// What a failed command's output shows the sandbox blocked: folders it
    /// couldn't write and hosts it couldn't reach. Claude Code's sandbox
    /// reports `<sandbox_violations>`; both sandboxes leave "operation not
    /// permitted: <path>"; Codex's network-off sandbox leaves DNS failures.
    /// With `scope`, only what the policy surfaces (docs/agent-permissions.md):
    /// a write outside the run's folders, a read of a private place, and a
    /// host; a failed read probe, a temporary or system folder, and the
    /// sandbox's own protection inside the folder (`.git/hooks`…) stay silent.
    static func blocked(inOutput output: String, command: String? = nil, scope: PermissionScope? = nil) -> [PermissionAsk] {
        var asks: [PermissionAsk] = []
        var seen = Set<String>()
        func add(_ ask: PermissionAsk) { if seen.insert(ask.tool + "|" + ask.subject).inserted { asks.append(ask) } }
        let text = output
        let full = command.map { "Command:\n\($0)\n\nOutput:\n\(output)" } ?? output
        for match in matches(#"deny network-outbound ([A-Za-z0-9.-]+)(?::\d+)?"#, in: text) {
            add(blockedDomain(match, command: command))
        }
        // Each path with what the output says about it: a write, a read, or unknown.
        var paths: [(path: String, write: Bool?)] = []
        for path in matches(#"deny file-write[^ ]* (/[^\n\r"'`]+)"#, in: text) { paths.append((path, true)) }
        for path in matches(#"[Rr]ead-only file system: (/[^\n\r"'`]+)"#, in: text) { paths.append((path, true)) }
        if scope != nil {
            for path in matches(#"deny file-read[^ ]* (/[^\n\r"'`]+)"#, in: text) { paths.append((path, false)) }
        }
        // Shells and tools print the path bare; Python and Node quote it
        // (`PermissionError: [Errno 1] Operation not permitted: '/path'`, `EPERM: …, open '/path'`).
        for pattern in [#"[Oo]peration not permitted: (/[^\n\r"'`]+)"#, #"(/[^\n\r:"'`]+): [Oo]peration not permitted"#,
                        #"[Oo]peration not permitted: ['"](/[^'"\n\r]+)['"]"#, #"EPERM: operation not permitted, \w+ '(/[^'\n\r]+)'"#] {
            for path in matches(pattern, in: text) { paths.append((path, nil)) }
        }
        for (path, evidence) in paths {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let folder = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
            guard folder.pathComponents.count > 2 else { continue }
            guard let scope else {
                add(PermissionAsk(kind: .blocked, tool: "folder", title: "Wants to change files in " + display(folder),
                                  subject: folder.path, reason: "The sandbox stopped a write to \(path).", full: full,
                                  suggestion: PermissionRule(kind: .folder, value: folder.path, write: true)))
                continue
            }
            // Inside the run's own folders the sandbox only refuses its built-in
            // protection (git hooks and config, settings): nothing to grant.
            if scope.isWritable(url) || contains(scope.root.path, url) || scope.isProtected(url) || isNoise(url) { continue }
            // Without a command (Codex's reply text) only writes are reported.
            let write = evidence ?? (command.map { commandWrites($0) } ?? true)
            if write {
                add(PermissionAsk(kind: .blocked, tool: "folder", title: "Wants to change files in " + display(folder),
                                  subject: folder.path, reason: "It’s outside this agent’s folder, so the sandbox stopped it.", full: full,
                                  suggestion: PermissionRule(kind: .folder, value: folder.path, write: true)))
            } else if scope.isSensitive(url) {
                add(PermissionAsk(kind: .blocked, tool: "read-folder", title: "Wants to read " + display(url),
                                  subject: folder.path, reason: "It’s a private place (keys, passwords or another app’s data), so the sandbox stopped it.",
                                  full: full, suggestion: PermissionRule(kind: .folder, value: folder.path)))
            }
        }
        for host in matches(#"Could not resolve host: ([A-Za-z0-9.-]+)"#, in: text) + matches(#"Failed to connect to ([A-Za-z0-9.-]+)"#, in: text) {
            add(blockedDomain(host, command: command))
        }
        if asks.isEmpty, text.range(of: #"nodename nor servname|Temporary failure in name resolution|getaddrinfo"#, options: .regularExpression) != nil,
           let command, let host = matches(#"https?://([A-Za-z0-9.-]+)"#, in: command).first {
            add(blockedDomain(host, command: command))
        }
        return asks.compactMap { ask in
            var ask = ask
            // A host the run may reach (or this Mac itself) failed for another reason: not a block.
            if let scope, ask.tool == "domain", scope.mayReach(ask.subject) || ["localhost", "127.0.0.1", "0.0.0.0"].contains(ask.subject) {
                return nil
            }
            if ask.full == output, let command { ask.full = "Command:\n\(command)\n\nOutput:\n\(output)" }
            return ask
        }
    }

    /// The blocked cards in one Claude Code Bash result. A failed command's
    /// whole output is read; a command that still exited 0 is read only for
    /// the `<sandbox_violations>` block Claude Code appends, which it does
    /// even then: `curl -s https://host | head` and a script that catches its
    /// own PermissionError both exit 0 (verified with claude 2.1.330).
    static func blocked(inToolResult output: String, failed: Bool, command: String?, scope: PermissionScope?) -> [PermissionAsk] {
        if failed { return blocked(inOutput: output, command: command, scope: scope) }
        guard let start = output.range(of: "<sandbox_violations>"),
              let end = output.range(of: "</sandbox_violations>", range: start.upperBound..<output.endIndex) else { return [] }
        return blocked(inOutput: String(output[start.lowerBound..<end.upperBound]), command: command, scope: scope).map { ask in
            var ask = ask
            ask.full = command.map { "Command:\n\($0)\n\nOutput:\n\(output)" } ?? output
            return ask
        }
    }

    private static func blockedDomain(_ host: String, command: String?) -> PermissionAsk {
        let host = host.lowercased()
        return PermissionAsk(kind: .blocked, tool: "domain", title: "Wants to reach \(host)", subject: host,
                             reason: "It isn’t on the allowed hosts, so the sandbox stopped it.", full: command ?? host,
                             suggestion: PermissionRule(kind: .domain, value: host))
    }

    /// A Claude Code `permission_denials` entry that never reached a card.
    static func denied(tool: String, input: [String: Any], root: URL?) -> PermissionAsk {
        var ask = ask(tool: tool, input: input, root: root)
        ask.kind = .blocked
        ask.reason = "Claude Code denied it without asking (a rule or a mode it can’t override from here)."
        return ask
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
            // Paths may hold spaces; a trailing "(reason)" isn't part of one.
            return String(text[range]).replacingOccurrences(of: #"\s+\([^)]*\)\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,;)").union(.whitespaces))
        }
    }
}

// MARK: - Policy: the sandbox is the boundary, not the card

/// Settings → "Agents ask before…".
enum PermissionLevel: String, Sendable, CaseIterable {
    /// Only risky actions (the default). Inside its folder and scratch
    /// folder an agent does anything without asking; the OS sandbox keeps
    /// its shell there. Cards: catastrophic actions, writes outside, private
    /// reads, new hosts, `request_access`, MCP tools the user didn't add.
    case risky
    /// Anything outside reading and editing files: every request that
    /// reaches Catalog is a card (PR #80's behaviour).
    case everything
}

/// What one run may touch: the policy's input, and the filter for blocked output.
struct PermissionScope: Sendable {
    /// The working directory: the workspace, or the note's folder.
    var root: URL
    var scratch: URL?
    /// Whether scripts may write `root` (false for a scratch-only run).
    var rootWritable = true
    /// Folders the user granted (read, or read-write).
    var granted: [PermissionRule] = []
    /// Whether the shell runs in the OS sandbox (`AgentScripting`).
    var sandboxed = false
    var level: PermissionLevel = .risky
    var home = URL(fileURLWithPath: NSHomeDirectory())
    /// Never auto-allowed and never offered as a rule: Catalog's permission store.
    var protected: [String] = []
    /// Hosts the shell may reach (`*.example.com` covers subdomains; `*` is the whole network).
    var hosts: [String] = []

    var quiet: Bool { level == .risky }

    /// Where the shell may write: the folder (unless scratch-only), scratch, and granted folders.
    var writableFolders: [URL] {
        var folders: [URL] = rootWritable ? [root] : []
        if let scratch { folders.append(scratch) }
        folders += granted.filter { $0.kind == .folder && $0.write }.map { URL(fileURLWithPath: $0.value) }
        return folders
    }

    func isWritable(_ url: URL) -> Bool { writableFolders.contains { PermissionRules.contains($0.path, url) } }

    func isProtected(_ url: URL) -> Bool { protected.contains { PermissionRules.contains($0, url) } }

    /// Keys, passwords, browser and other apps' data, Catalog's permission
    /// store: unless the user granted that folder (never the store).
    func isSensitive(_ url: URL) -> Bool {
        if isProtected(url) { return true }
        guard PermissionRules.sensitivePaths(home: home).contains(where: { PermissionRules.contains($0, url) }),
              !PermissionRules.readableInSensitive(home: home).contains(where: { PermissionRules.contains($0, url) }) else { return false }
        return !granted.contains { $0.kind == .folder && PermissionRules.contains($0.value, url) }
    }

    func mayReach(_ host: String) -> Bool { PermissionRules.host(host, matches: hosts) }
}

/// A catastrophic shell action, in plain language for the card.
struct PermissionDanger: Equatable, Sendable {
    var headline: String
    var reason: String
}

extension PermissionRules {
    // MARK: Lists (documented in docs/agent-permissions.md)

    /// Hosts the sandboxed shell reaches without asking: package registries
    /// and code hosts, so installs and clones just work. Not `api.github.com`
    /// (with a token it can create gists and issues).
    static let defaultHosts: [String] = [
        // JavaScript
        "registry.npmjs.org", "registry.yarnpkg.com", "repo.yarnpkg.com", "nodejs.org", "jsr.io", "deno.land",
        // Python
        "pypi.org", "files.pythonhosted.org",
        // Rust
        "crates.io", "index.crates.io", "static.crates.io", "static.rust-lang.org",
        // Go
        "proxy.golang.org", "sum.golang.org",
        // Ruby, JVM, PHP, Dart, Elixir
        "rubygems.org", "index.rubygems.org", "repo.maven.apache.org", "repo1.maven.org", "plugins.gradle.org",
        "services.gradle.org", "repo.packagist.org", "packagist.org", "pub.dev", "repo.hex.pm",
        // Swift and Apple platforms, Homebrew
        "swiftpackageindex.com", "download.swift.org", "cdn.cocoapods.org", "formulae.brew.sh",
        // Code hosts
        "github.com", "codeload.github.com", "*.githubusercontent.com", "gitlab.com", "bitbucket.org",
    ]

    /// Private places: reading them asks, and the sandboxed shell can't read
    /// them at all (`sandbox.filesystem.denyRead`).
    static func sensitivePaths(home: URL) -> [String] {
        [".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".netrc", ".git-credentials", ".pypirc",
         ".config/gh", ".config/gcloud", ".config/op", ".gem/credentials", ".cargo/credentials", ".cargo/credentials.toml",
         ".password-store", ".codex", ".zsh_history", ".bash_history",
         "Library/Keychains", "Library/Application Support", "Library/Safari", "Library/Cookies", "Library/Mail",
         "Library/Messages", "Library/Containers", "Library/Group Containers", "Library/Accounts"]
            .map { home.appendingPathComponent($0).path } + ["/Library/Keychains"]
    }

    /// Developer tools' settings inside those places, read on every run
    /// (`go env`, pip, Poetry): readable again (`sandbox.filesystem.allowRead`).
    static func readableInSensitive(home: URL) -> [String] {
        ["go", "pip", "pypoetry", "pdm", "hatch"].map { home.appendingPathComponent("Library/Application Support/\($0)").path }
    }

    /// Folders that builds regenerate: deleting them is ordinary cleanup, and
    /// their files don't count toward "a large share" of the folder.
    static let regenerable: Set<String> = [
        "node_modules", "build", "Build", "dist", "out", ".build", "target", "DerivedData", "__pycache__", ".venv", "venv",
        ".tox", ".next", ".nuxt", ".cache", ".parcel-cache", "coverage", "Pods", ".gradle", ".pytest_cache", ".mypy_cache",
        ".ruff_cache", ".turbo", ".svelte-kit", "tmp", ".tmp",
    ]

    /// A delete asks when it would remove at least this many files…
    static let largeDelete = 500
    /// …or at least half the folder's files, if that's at least this many.
    static let shareDeleteMinimum = 20
    /// Counting stops here.
    static let countLimit = 20_000

    /// Programs that act through system services outside the sandbox (other
    /// apps, launchd, preferences, the Keychain, disks), with why.
    static let outsideSandbox: [String: String] = [
        "osascript": "osascript controls other apps, which aren’t sandboxed.",
        "open": "open hands files and URLs to other apps, which aren’t sandboxed.",
        "launchctl": "launchctl starts background jobs outside the sandbox.",
        "crontab": "crontab schedules commands that run later, outside the sandbox.",
        "at": "at schedules commands that run later, outside the sandbox.",
        "defaults": "defaults changes apps’ settings outside the sandbox.",
        "security": "security reads and changes the Keychain.",
        "diskutil": "diskutil can erase and change disks.",
        "shortcuts": "Shortcuts run outside the sandbox.",
        "automator": "Automator workflows run outside the sandbox.",
    ]

    static func host(_ host: String, matches patterns: [String]) -> Bool {
        let host = host.lowercased()
        return patterns.contains { pattern in
            let pattern = pattern.lowercased()
            if pattern == "*" { return true }
            if pattern.hasPrefix("*.") { return host.hasSuffix(pattern.dropFirst(1)) }
            return host == pattern
        }
    }

    /// Git hooks and config, agent settings: changing them can run commands
    /// outside the sandbox later, so even inside the folder that asks.
    static func isConfiguration(_ url: URL) -> Bool {
        let parts = url.standardizedFileURL.pathComponents
        for (index, part) in parts.enumerated() where index + 1 < parts.count {
            if part == ".git", ["hooks", "config"].contains(parts[index + 1]) { return true }
            if part == ".claude", parts[index + 1].hasPrefix("settings") || parts[index + 1] == "hooks" { return true }
            if part == ".codex" { return true }
        }
        return parts.last == ".mcp.json"
    }

    /// A blocked path no one needs to hear about: the system's temporary
    /// folders and read-only system locations.
    static func isNoise(_ url: URL) -> Bool {
        let path = resolved(url).path
        let temporary = resolved(URL(fileURLWithPath: NSTemporaryDirectory())).path
        if path == temporary || (path as NSString).deletingLastPathComponent == temporary { return true }
        return ["/tmp", "/private/tmp", "/dev", "/System", "/usr", "/bin", "/sbin", "/etc", "/private/etc", "/private/var/db", "/Library/Apple"]
            .contains { path == $0 || path.hasPrefix($0 + "/") } && !path.hasPrefix("/usr/local")
    }

    /// Whether a failed command was writing (rather than only reading): a
    /// redirect to a file, or a program that isn't a reader.
    static func commandWrites(_ command: String) -> Bool {
        let cleaned = command.replacingOccurrences(of: #"\d?>&\d|&?\d?>\s*/dev/null"#, with: "", options: .regularExpression)
        if cleaned.contains(">") { return true }
        let readers: Set<String> = ["ls", "cat", "head", "tail", "less", "more", "stat", "file", "wc", "grep", "egrep", "rg", "ag",
                                    "find", "fd", "du", "df", "readlink", "realpath", "test", "[", "which", "type", "cd", "pwd",
                                    "echo", "printf", "diff", "cmp", "md5", "shasum", "xattr", "mdls", "tree", "jq", "sort", "uniq"]
        return shellSegments(command).contains { segment in
            guard let program = segment.first?.literal else { return true }
            return !readers.contains((program as NSString).lastPathComponent)
        }
    }

    // MARK: Deciding

    /// What Claude Code's permission prompt (and the Claude API's file tools)
    /// get: nil to allow without a card, else the card. At `.everything`
    /// every request is a card, as before.
    static func decide(tool: String, input: [String: Any], scope: PermissionScope, serverNames: [String: String] = [:]) -> PermissionAsk? {
        let fileURL = path(tool: tool, input: input, root: scope.root)
        guard scope.quiet else {
            var card = ask(tool: tool, input: input, root: scope.root, serverNames: serverNames)
            if let fileURL, scope.isProtected(fileURL) { card.suggestion = nil }
            return card
        }
        let said = (input["description"] as? String).map { " The agent says: “\($0)”." } ?? ""
        switch tool {
        case "Bash":
            let command = input["command"] as? String ?? ""
            if input["dangerouslyDisableSandbox"] as? Bool == true {
                return dangerAsk(PermissionDanger(headline: "Wants to run a command outside the sandbox",
                                                  reason: "The agent asked to turn the sandbox off for it; if you allow, Catalog still runs it sandboxed."),
                                 command: command, input: input)
            }
            // Not sandboxed (the user turned the sandbox off): every command that reaches Catalog asks, as before.
            guard scope.sandboxed else { return ask(tool: tool, input: input, root: scope.root, serverNames: serverNames) }
            return danger(in: command, scope: scope).map { dangerAsk($0, command: command, input: input) }
        case _ where readTools.contains(tool):
            guard let fileURL, scope.isSensitive(fileURL) else { return nil }
            var card = ask(tool: tool, input: input, root: scope.root)
            card.reason = "It’s a private place (keys, passwords or another app’s data)." + said
            if scope.isProtected(fileURL) { card.suggestion = nil }
            return card
        case _ where writeTools.contains(tool):
            guard let fileURL else { return nil }
            if isConfiguration(fileURL) {
                var card = ask(tool: tool, input: input, root: scope.root)
                card.reason = "Git hooks and config and agent settings can run commands outside the sandbox." + said
                card.suggestion = nil
                return card
            }
            // File tools may always change the working directory (a scratch-only
            // run keeps only the shell out of it).
            if scope.isWritable(fileURL) || contains(scope.root.path, fileURL) { return nil }
            var card = ask(tool: tool, input: input, root: scope.root)
            if scope.isProtected(fileURL) { card.suggestion = nil }
            return card
        case "WebFetch", "WebSearch":
            return nil
        case _ where tool.hasPrefix("mcp__"):
            let server = tool.dropFirst(5).components(separatedBy: "__").first ?? ""
            // Catalog's own servers, and servers the user added in Settings.
            if server.hasPrefix("catalog-") || serverNames[server] != nil { return nil }
            var card = ask(tool: tool, input: input, root: scope.root, serverNames: serverNames)
            card.reason = "Its server isn’t one you added in Catalog’s Settings." + said
            return card
        default:
            // Claude Code's own tools (Task, TodoWrite, ToolSearch…): the risky ones are above.
            return nil
        }
    }

    static func dangerAsk(_ danger: PermissionDanger, command: String, input: [String: Any]) -> PermissionAsk {
        let said = (input["description"] as? String).map { " The agent says: “\($0)”." } ?? ""
        return PermissionAsk(kind: .tool, tool: "Bash", title: danger.headline, subject: command, reason: danger.reason + said,
                             full: pretty(input), suggestion: nil)
    }

    /// The catastrophic action in a shell command, if any (the list in
    /// docs/agent-permissions.md). Everything else is left to the sandbox.
    static func danger(in command: String, scope: PermissionScope) -> PermissionDanger? {
        var analysis = ShellAnalysis(scope: scope)
        return analysis.run(command, depth: 0)
    }

    /// Files under `url`, not counting `.git` and folders builds regenerate.
    static func countFiles(_ url: URL, limit: Int = countLimit) -> Int {
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                              options: [], errorHandler: { _, _ in true }) else { return 0 }
        var count = 0
        for case let item as URL in enumerator {
            let values = try? item.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            if values?.isSymbolicLink == true { continue }
            if values?.isDirectory == true {
                if item.lastPathComponent == ".git" || regenerable.contains(item.lastPathComponent) { enumerator.skipDescendants() }
                continue
            }
            count += 1
            if count >= limit { break }
        }
        return count
    }

    static func relative(_ url: URL, to root: URL) -> String {
        let path = url.path, base = root.path
        return path.hasPrefix(base + "/") ? String(path.dropFirst(base.count + 1)) : display(url)
    }

    // MARK: Shell words

    /// Splits a command into simple commands (at `;`, `&&`, `||`, `|`, `&`,
    /// newlines and parentheses), quotes removed and expansions kept as
    /// parts; command substitutions are analysed as commands of their own,
    /// redirect targets and here-document bodies left out. Not a full shell
    /// parser: what it can't follow becomes `.unknown`.
    static func shellSegments(_ command: String, depth: Int = 0) -> [[ShellWord]] {
        guard depth < 4 else { return [] }
        var scanner = ShellScanner(Array(command), depth: depth)
        return scanner.scan()
    }
}

/// One shell word: text, variables and what can't be known.
struct ShellWord: Equatable, Sendable {
    enum Part: Equatable, Sendable { case text(String), variable(String), unknown }
    var parts: [Part] = []
    /// An unquoted `*`, `?` or `[`.
    var glob = false
    /// As written (quotes kept), for cards.
    var raw = ""

    /// The word when it's plain text.
    var literal: String? {
        var result = ""
        for part in parts {
            guard case .text(let text) = part else { return nil }
            result += text
        }
        return result
    }

    /// The word with variables as `${NAME}`, for analysing a `sh -c` script.
    var script: String {
        parts.map { part -> String in
            switch part {
            case .text(let text): text
            case .variable(let name): "${\(name)}"
            case .unknown: "${__unknown__}"
            }
        }.joined()
    }
}

private struct ShellScanner {
    let c: [Character]
    let depth: Int
    var i = 0
    var segments: [[ShellWord]] = []
    var nested: [[ShellWord]] = []
    var words: [ShellWord] = []
    var word = ShellWord()
    var inWord = false
    var redirectTarget = false
    var heredocs: [(delimiter: String, tabs: Bool)] = []
    var quote: Character?

    init(_ characters: [Character], depth: Int) {
        c = characters
        self.depth = depth
    }

    mutating func scan() -> [[ShellWord]] {
        while i < c.count {
            let ch = c[i]
            if let q = quote {
                if ch == q { quote = nil; word.raw.append(ch); i += 1; continue }
                if q == "\"" {
                    if ch == "\\", i + 1 < c.count { text(String(c[i + 1])); i += 2; continue }
                    if ch == "$" { dollar(); continue }
                    if ch == "`" { backtick(); continue }
                }
                text(String(ch))
                i += 1
                continue
            }
            switch ch {
            case "'", "\"":
                quote = ch; inWord = true; word.raw.append(ch); i += 1
            case "\\":
                if i + 1 < c.count, !c[i + 1].isNewline { text(String(c[i + 1])) }
                i += 2
            case "$":
                dollar()
            case "`":
                backtick()
            case " ", "\t":
                endWord(); i += 1
            case _ where ch.isNewline:
                endSegment()
                i += 1
                skipHeredocs()
            case ";", "&", "|", "(", ")":
                endSegment(); i += 1
            case "<", ">":
                redirect(ch)
            case "#" where !inWord:
                while i < c.count, !c[i].isNewline { i += 1 }
            case "*", "?", "[":
                word.glob = true; text(String(ch)); i += 1
            default:
                text(String(ch)); i += 1
            }
        }
        endSegment()
        return segments + nested
    }

    mutating func text(_ string: String) {
        inWord = true
        word.raw += string
        if case .text(let existing)? = word.parts.last { word.parts[word.parts.count - 1] = .text(existing + string) } else { word.parts.append(.text(string)) }
    }

    mutating func endWord() {
        if inWord {
            if redirectTarget { redirectTarget = false } else { words.append(word) }
        }
        word = ShellWord()
        inWord = false
    }

    mutating func endSegment() {
        endWord()
        if !words.isEmpty { segments.append(words) }
        words = []
    }

    /// The index of the `)` closing the `(` at `open` (c.count if none).
    func closing(_ open: Int) -> Int {
        var level = 0
        var inner: Character?
        var j = open
        while j < c.count {
            let ch = c[j]
            if let q = inner {
                if ch == q { inner = nil } else if ch == "\\" && q == "\"" { j += 1 }
            } else if ch == "'" || ch == "\"" {
                inner = ch
            } else if ch == "\\" {
                j += 1
            } else if ch == "(" {
                level += 1
            } else if ch == ")" {
                level -= 1
                if level == 0 { return j }
            }
            j += 1
        }
        return c.count
    }

    mutating func substitution(from start: Int, to end: Int) {
        let stop = min(end, c.count)
        let inner = start < stop ? String(c[start..<stop]) : ""
        nested += PermissionRules.shellSegments(inner, depth: depth + 1)
        inWord = true
        word.raw += "$(" + inner + ")"
        word.parts.append(inner.trimmingCharacters(in: .whitespaces) == "pwd" ? .variable("PWD") : .unknown)
    }

    mutating func dollar() {
        let next: Character = i + 1 < c.count ? c[i + 1] : " "
        if next == "(" {
            let end = closing(i + 1)
            if i + 2 < c.count, c[i + 2] == "(" {
                inWord = true; word.parts.append(.unknown); word.raw += "$((…))"
            } else {
                substitution(from: i + 2, to: end)
            }
            i = end + 1
            return
        }
        if next == "{" {
            let end = i + 2 < c.count ? (c[(i + 2)...].firstIndex(of: "}") ?? c.count) : c.count
            let inner = i + 2 < end ? String(c[(i + 2)..<end]) : ""
            inWord = true
            word.raw += "${" + inner + "}"
            word.parts.append(inner.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil ? .variable(inner) : .unknown)
            i = end + 1
            return
        }
        if next.isLetter || next == "_" {
            var j = i + 1
            var name = ""
            while j < c.count, c[j].isLetter || c[j].isNumber || c[j] == "_" { name.append(c[j]); j += 1 }
            inWord = true
            word.raw += "$" + name
            word.parts.append(.variable(name))
            i = j
            return
        }
        if next.isNumber || "@*#?$!-".contains(next) {
            inWord = true; word.parts.append(.unknown); word.raw += "$" + String(next)
            i += 2
            return
        }
        text("$")
        i += 1
    }

    mutating func backtick() {
        var j = i + 1
        while j < c.count, c[j] != "`" {
            if c[j] == "\\" { j += 1 }
            j += 1
        }
        substitution(from: i + 1, to: j)
        i = j + 1
    }

    mutating func redirect(_ ch: Character) {
        // A file descriptor number before it isn't a word.
        if inWord, let literal = word.literal, !literal.isEmpty, literal.allSatisfy(\.isNumber) {
            word = ShellWord(); inWord = false
        } else {
            endWord()
        }
        if i + 1 < c.count, c[i + 1] == "(" {
            let end = closing(i + 1)
            substitution(from: i + 2, to: end)
            word = ShellWord(); inWord = false
            i = end + 1
            return
        }
        if ch == "<", i + 2 < c.count, c[i + 1] == "<", c[i + 2] != "<" {
            i += 2
            var tabs = false
            if i < c.count, c[i] == "-" { tabs = true; i += 1 }
            while i < c.count, c[i] == " " || c[i] == "\t" { i += 1 }
            var delimiter = ""
            while i < c.count, !" \t\n;|&<>()".contains(c[i]) {
                if !"'\"\\".contains(c[i]) { delimiter.append(c[i]) }
                i += 1
            }
            heredocs.append((delimiter, tabs))
            return
        }
        i += 1
        while i < c.count, ">|<".contains(c[i]) { i += 1 }
        if i < c.count, c[i] == "&" {
            // `>&2`, `2>&1`: a descriptor, not a file.
            i += 1
            while i < c.count, c[i].isNumber || c[i] == "-" { i += 1 }
        } else {
            redirectTarget = true
        }
    }

    /// Here-document bodies are text, not commands.
    mutating func skipHeredocs() {
        while !heredocs.isEmpty {
            let heredoc = heredocs.removeFirst()
            while i < c.count {
                var j = i
                while j < c.count, !c[j].isNewline { j += 1 }
                var line = String(c[i..<j])
                if heredoc.tabs { line = String(line.drop { $0 == "\t" }) }
                i = j + 1
                if line == heredoc.delimiter { break }
            }
        }
    }
}

/// Follows a command's simple commands in order (its `cd`s, variables and
/// `for` loops) looking for the catastrophic actions.
private struct ShellAnalysis {
    let scope: PermissionScope
    let root: URL
    var cwd: URL?
    var variables: [String: [String]] = [:]
    var globVariables: Set<String> = []
    var rootFiles: Int?

    init(scope: PermissionScope) {
        self.scope = scope
        root = PermissionRules.resolved(scope.root)
        cwd = scope.root
        variables["HOME"] = [scope.home.path]
        variables["TMPDIR"] = [NSTemporaryDirectory()]
    }

    mutating func run(_ command: String, depth: Int) -> PermissionDanger? {
        guard depth < 4 else { return nil }
        for segment in PermissionRules.shellSegments(command) {
            if let danger = check(segment, depth: depth) { return danger }
        }
        return nil
    }

    /// A word's possible values; nil when it depends on something unknown.
    func expand(_ word: ShellWord) -> [String]? {
        var results = [""]
        for part in word.parts {
            switch part {
            case .text(let text):
                results = results.map { $0 + text }
            case .variable(let name):
                let values: [String]
                if name == "PWD" {
                    guard let cwd else { return nil }
                    values = [cwd.path]
                } else if let known = variables[name] {
                    values = known
                } else {
                    return nil
                }
                results = results.flatMap { prefix in values.map { prefix + $0 } }
            case .unknown:
                return nil
            }
        }
        return results.map { $0 == "~" || $0.hasPrefix("~/") ? scope.home.path + $0.dropFirst() : $0 }
    }

    func url(_ value: String) -> URL? {
        if value.hasPrefix("/") { return URL(fileURLWithPath: value).standardizedFileURL }
        guard let cwd else { return nil }
        return URL(fileURLWithPath: value, relativeTo: cwd).standardizedFileURL.absoluteURL
    }

    mutating func check(_ segment: [ShellWord], depth: Int) -> PermissionDanger? {
        var words = segment.filter { $0.literal != "{" && $0.literal != "}" }
        while let first = words.first?.literal, ["do", "then", "else", "elif", "if", "while", "until", "!", "done", "fi"].contains(first) {
            words.removeFirst()
        }
        guard let first = words.first else { return nil }
        // `for NAME in words`: the loop's variable takes each word.
        if first.literal == "for", words.count >= 2, let name = words[1].literal {
            let items = words.count > 3 && words[2].literal == "in" ? Array(words[3...]) : []
            let values = items.map { expand($0) }
            if !items.isEmpty, values.allSatisfy({ $0 != nil }) {
                variables[name] = values.flatMap { $0 ?? [] }
                if items.contains(where: \.glob) { globVariables.insert(name) } else { globVariables.remove(name) }
            } else {
                variables[name] = nil
            }
            return nil
        }
        // Leading `NAME=value`: on its own an assignment, else for that command only.
        while let word = words.first, case .text(let text)? = word.parts.first, let equals = text.firstIndex(of: "="),
              text[..<equals].range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil {
            if words.count == 1 {
                let name = String(text[..<equals])
                var value = word
                value.parts[0] = .text(String(text[text.index(after: equals)...]))
                if let known = expand(value) {
                    variables[name] = known
                } else if word.raw.contains("mktemp") {
                    variables[name] = [NSTemporaryDirectory() + "mktemp"]
                } else {
                    variables[name] = nil
                }
                globVariables.remove(name)
            }
            words.removeFirst()
        }
        var xargs = false
        while true {
            guard let program = words.first.flatMap({ expand($0)?.first }) else { return nil }
            let name = (program as NSString).lastPathComponent
            switch name {
            case "sudo", "doas", "su":
                return PermissionDanger(headline: "Wants to run a command as administrator (\(name))",
                                        reason: "With \(name) a command can change anything on this Mac, outside the sandbox.")
            case "env":
                words.removeFirst()
                while let next = words.first?.literal, next.hasPrefix("-") || next.contains("=") {
                    words.removeFirst()
                    if ["-u", "-S", "-P", "-C"].contains(next), !words.isEmpty { words.removeFirst() }
                }
            case "command", "builtin", "exec", "nohup", "time", "noglob", "caffeinate":
                words.removeFirst()
                while words.first?.literal?.hasPrefix("-") == true { words.removeFirst() }
            case "nice", "timeout", "gtimeout":
                words.removeFirst()
                while let next = words.first?.literal, next.hasPrefix("-") {
                    words.removeFirst()
                    if ["-n", "-s", "-k"].contains(next), !words.isEmpty { words.removeFirst() }
                }
                if name != "nice", !words.isEmpty { words.removeFirst() } // the duration
            case "xargs":
                words.removeFirst()
                xargs = true
                while let next = words.first?.literal, next.hasPrefix("-") {
                    words.removeFirst()
                    if ["-I", "-n", "-P", "-L", "-d", "-E", "-s", "-J", "-R", "-S"].contains(next), !words.isEmpty { words.removeFirst() }
                }
            default:
                return command(name, Array(words.dropFirst()), xargs: xargs, depth: depth)
            }
        }
    }

    mutating func command(_ name: String, _ args: [ShellWord], xargs: Bool, depth: Int) -> PermissionDanger? {
        switch name {
        case "cd", "pushd":
            guard let target = args.first(where: { $0.literal?.hasPrefix("-") != true }) else {
                cwd = scope.home
                return nil
            }
            if let values = expand(target), values.count == 1 { cwd = url(values[0]) } else { cwd = nil }
            return nil
        case "popd":
            cwd = nil
            return nil
        case "rm":
            var recursive = false
            var options = true
            var targets: [ShellWord] = []
            for arg in args {
                if options, let flag = arg.literal, flag.hasPrefix("-"), flag != "-" {
                    if flag == "--" {
                        options = false
                    } else if flag == "--recursive" || (!flag.hasPrefix("--") && (flag.contains("r") || flag.contains("R"))) {
                        recursive = true
                    }
                    continue
                }
                targets.append(arg)
            }
            if xargs, recursive { return unknownDelete("what xargs reads") }
            return deletes(targets, recursive: recursive)
        case "find":
            return find(args)
        case "git":
            return git(args)
        case "sh", "bash", "zsh", "dash", "ksh":
            guard let index = args.firstIndex(where: { ($0.literal ?? "").hasPrefix("-") && ($0.literal ?? "").contains("c") }),
                  index + 1 < args.count else { return nil }
            return run(args[index + 1].script, depth: depth + 1)
        case "eval":
            return run(args.map(\.script).joined(separator: " "), depth: depth + 1)
        default:
            guard let why = PermissionRules.outsideSandbox[name] else { return nil }
            if name == "defaults", !["write", "delete", "import", "rename", "remove"].contains(args.first?.literal ?? "") { return nil }
            return PermissionDanger(headline: "Wants to run \(name), outside the sandbox", reason: why)
        }
    }

    mutating func find(_ args: [ShellWord]) -> PermissionDanger? {
        var starts: [ShellWord] = []
        var index = 0
        while index < args.count {
            let literal = args[index].literal ?? ""
            if literal.hasPrefix("-") || literal == "(" || literal == "!" { break }
            starts.append(args[index])
            index += 1
        }
        let rest = args[index...].map { $0.literal ?? "" }
        let pairs = Array(zip(rest, rest.dropFirst()))
        let deleting = rest.contains("-delete")
            || pairs.contains { ["-exec", "-execdir", "-ok", "-okdir"].contains($0.0) && ["rm", "/bin/rm"].contains($0.1) }
        guard deleting else { return nil }
        // A name, age or size test narrows it to particular files: ordinary cleanup.
        let narrowing: Set<String> = ["-name", "-iname", "-path", "-ipath", "-wholename", "-iwholename", "-regex", "-iregex", "-newer",
                                      "-newermt", "-mtime", "-mmin", "-atime", "-amin", "-ctime", "-cmin", "-size", "-user", "-group",
                                      "-perm", "-links", "-inum", "-samefile"]
        if rest.contains("-empty") || pairs.contains(where: { narrowing.contains($0.0) && $0.1 != "*" }) { return nil }
        if starts.isEmpty { starts = [ShellWord(parts: [.text(".")], raw: ".")] }
        return deletes(starts, recursive: true)
    }

    func git(_ args: [ShellWord]) -> PermissionDanger? {
        var index = 0
        while index < args.count, let option = args[index].literal, option.hasPrefix("-") {
            index += ["-C", "-c", "--git-dir", "--work-tree", "--namespace"].contains(option) ? 2 : 1
        }
        guard index < args.count, let sub = args[index].literal else { return nil }
        let flags = args[(index + 1)...].compactMap(\.literal)
        let short = flags.filter { $0.hasPrefix("-") && !$0.hasPrefix("--") }.joined()
        switch sub {
        case "clean":
            let force = short.contains("f") || flags.contains("--force")
            let dry = short.contains("n") || flags.contains("--dry-run")
            guard force, !dry else { return nil }
            return PermissionDanger(headline: "Wants to delete untracked files (git clean)",
                                    reason: "Files git doesn’t track can’t be brought back from git afterwards.")
        case "push":
            let force = short.contains("f") || flags.contains { ["--force", "--mirror", "--force-if-includes"].contains($0) || $0.hasPrefix("--force-with-lease") }
                || flags.contains { $0.hasPrefix("+") }
            if force {
                return PermissionDanger(headline: "Wants to force-push, rewriting history on the remote",
                                        reason: "Commits on the remote that aren’t in this copy would be lost for everyone.")
            }
            if short.contains("d") || flags.contains("--delete") || flags.contains(where: { $0.hasPrefix(":") && $0.count > 1 }) {
                return PermissionDanger(headline: "Wants to delete a branch or tag on the remote",
                                        reason: "Others lose it too, and it can’t be undone from here.")
            }
            return nil
        case "filter-branch", "filter-repo":
            return PermissionDanger(headline: "Wants to rewrite the whole git history (\(sub))",
                                    reason: "Every commit changes; pushed branches would need a force-push.")
        default:
            return nil
        }
    }

    func unknownDelete(_ what: String) -> PermissionDanger {
        PermissionDanger(headline: "Wants to run a recursive delete Catalog can’t check",
                         reason: "What it deletes (\(what)) depends on a variable or earlier output.")
    }

    /// `rm`'s or `find -delete`'s targets: the folder itself (or a folder
    /// holding it), a `.git`, or a large share of the folder's files ask.
    /// What lies outside the run's folders is the sandbox's to stop.
    mutating func deletes(_ targets: [ShellWord], recursive: Bool) -> PermissionDanger? {
        var files = 0
        var named: [URL] = []
        for target in targets {
            guard let values = expand(target) else {
                if recursive { return unknownDelete(target.raw) }
                continue
            }
            let glob = target.glob || target.parts.contains { part in
                if case .variable(let name) = part { return globVariables.contains(name) }
                return false
            }
            for value in values {
                var candidates: [URL]
                if glob, value.contains(where: { "*?[".contains($0) }) {
                    guard let matched = matches(value) else {
                        if recursive { return unknownDelete(target.raw) }
                        continue
                    }
                    if recursive, matched.directory == root, (value as NSString).lastPathComponent == "*", !matched.urls.isEmpty {
                        return PermissionDanger(headline: "Wants to delete everything in the \(root.lastPathComponent) folder",
                                                reason: "Every file in the folder the agent works in would go; a shell delete doesn’t use the Bin.")
                    }
                    candidates = matched.urls
                } else {
                    guard let url = url(value) else {
                        if recursive { return unknownDelete(target.raw) }
                        continue
                    }
                    candidates = [url]
                }
                for candidate in candidates {
                    // `rm -rf link` removes the link; `rm -rf link/` what it points to.
                    let follow = value.hasSuffix("/") || value.hasSuffix("/.") || value == "." || value == ".."
                    let real = follow ? PermissionRules.resolved(candidate)
                        : PermissionRules.resolved(candidate.deletingLastPathComponent()).appendingPathComponent(candidate.lastPathComponent)
                    if recursive, root.pathComponents.starts(with: real.pathComponents) {
                        let whole = real.pathComponents.count == root.pathComponents.count
                        return PermissionDanger(headline: whole ? "Wants to delete the whole \(root.lastPathComponent) folder"
                                                    : "Wants to delete \(PermissionRules.display(real)), which holds this whole folder",
                                                reason: "Everything in the folder the agent works in would go; a shell delete doesn’t use the Bin.")
                    }
                    let inScratch = scope.scratch.map { PermissionRules.contains($0.path, real) } ?? false
                    guard scope.isWritable(real), !inScratch else { continue }
                    var isFolder: ObjCBool = false
                    guard FileManager.default.fileExists(atPath: real.path, isDirectory: &isFolder) else { continue }
                    if real.lastPathComponent == ".git" {
                        guard recursive || !isFolder.boolValue else { continue }
                        return PermissionDanger(headline: "Wants to delete the git history (\(PermissionRules.relative(real, to: root)))",
                                                reason: "Every commit that isn’t pushed would be lost.")
                    }
                    if isFolder.boolValue {
                        guard recursive, !PermissionRules.regenerable.contains(real.lastPathComponent) else { continue }
                        files += PermissionRules.countFiles(real)
                    } else {
                        files += 1
                    }
                    named.append(real)
                }
            }
        }
        guard files > 0 else { return nil }
        let total = rootFiles ?? PermissionRules.countFiles(root)
        rootFiles = total
        guard files >= PermissionRules.largeDelete || (files >= PermissionRules.shareDeleteMinimum && files * 2 >= total) else { return nil }
        let count = files >= PermissionRules.countLimit ? "over \(PermissionRules.countLimit.formatted())" : files.formatted()
        let share = files * 2 >= total ? "That’s most of the files in \(root.lastPathComponent)" : "That’s a lot of files"
        if named.count == 1, let only = named.first {
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: only.path, isDirectory: &isFolder), isFolder.boolValue {
                return PermissionDanger(headline: "Wants to delete the \(only.lastPathComponent) folder (\(count) files)",
                                        reason: share + "; a shell delete doesn’t use the Bin.")
            }
        }
        return PermissionDanger(headline: "Wants to delete \(count) files", reason: share + "; a shell delete doesn’t use the Bin.")
    }

    /// A glob's matches in its folder (one level; the folder part must be plain).
    func matches(_ pattern: String) -> (directory: URL, urls: [URL])? {
        let folder = (pattern as NSString).deletingLastPathComponent
        let name = (pattern as NSString).lastPathComponent
        guard !folder.contains(where: { "*?[".contains($0) }), let directory = url(folder.isEmpty ? "." : folder) else { return nil }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        let urls = entries.filter { entry in
            (name.hasPrefix(".") || !entry.hasPrefix(".")) && fnmatch(name, entry, 0) == 0
        }.map { directory.appendingPathComponent($0) }
        return (PermissionRules.resolved(directory), urls)
    }
}
