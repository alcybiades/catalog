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

    /// How a CLI's permission request reads on its card.
    static func ask(tool: String, input: [String: Any], root: URL?, serverNames: [String: String] = [:]) -> PermissionAsk {
        let full = pretty(input)
        let said = (input["description"] as? String).map { " The agent says: “\($0)”." } ?? ""
        let suggestion = suggestion(tool: tool, input: input, root: root)
        switch tool {
        case "Bash":
            let command = input["command"] as? String ?? ""
            let why = simpleWords(command) == nil
                ? "It isn’t a single simple command (it has operators, redirects or substitutions), so it can’t run sandboxed without asking."
                : "Only sandboxed scripts and read-only commands run without asking."
            return PermissionAsk(kind: .tool, tool: tool, title: "Run a shell command", subject: command, reason: why + said,
                                 full: full, suggestion: suggestion)
        case "WebFetch":
            return PermissionAsk(kind: .tool, tool: tool, title: "Fetch a web page", subject: input["url"] as? String ?? full,
                                 reason: "Web access isn’t pre-approved for this agent." + said, full: full, suggestion: suggestion)
        case _ where readTools.contains(tool) || writeTools.contains(tool):
            let path = Self.path(tool: tool, input: input, root: root)?.path ?? full
            let write = writeTools.contains(tool)
            return PermissionAsk(kind: .tool, tool: tool, title: write ? "Change a file outside the workspace" : "Read outside the workspace",
                                 subject: path, reason: "It’s outside the folders this agent can reach (its workspace and scratch folder)." + said,
                                 full: full, suggestion: suggestion)
        default:
            var title = "Use \(tool)"
            if tool.hasPrefix("mcp__") {
                let parts = tool.dropFirst(5).components(separatedBy: "__")
                let server = parts.first ?? ""
                title = "Use \(serverNames[server] ?? server) · \(parts.dropFirst().joined(separator: "__"))"
            }
            return PermissionAsk(kind: .tool, tool: tool, title: title, subject: full,
                                 reason: "This tool isn’t pre-approved." + said, full: full, suggestion: suggestion)
        }
    }

    /// `request_access`'s card, or why the request is malformed.
    static func accessAsk(_ input: [String: Any]) -> Result<PermissionAsk, AccessError> {
        let reason = (input["reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !reason.isEmpty else { return .failure(AccessError("Say why in \"reason\".")) }
        let full = pretty(input)
        if let raw = (input["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            let expanded = (raw as NSString).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return .failure(AccessError("\"path\" must be absolute (or start with ~).")) }
            let folder = URL(fileURLWithPath: expanded).standardizedFileURL
            guard folder.pathComponents.count > 2 else { return .failure(AccessError("Ask for a specific folder, not \(folder.path).")) }
            let write = (input["access"] as? String ?? "read") == "read-write"
            return .success(PermissionAsk(kind: .access, tool: "request_access",
                                          title: write ? "Read and write a folder outside the workspace" : "Read a folder outside the workspace",
                                          subject: folder.path, reason: "The agent says: “\(reason)”", full: full,
                                          suggestion: PermissionRule(kind: .folder, value: folder.path, write: write)))
        }
        if let raw = (input["domain"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !raw.isEmpty {
            let domain = host(raw) ?? raw
            guard isDomain(domain) else { return .failure(AccessError("\"domain\" must be a host name such as example.com.")) }
            return .success(PermissionAsk(kind: .access, tool: "request_access", title: "Reach a network domain",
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
    static func blocked(inOutput output: String, command: String? = nil) -> [PermissionAsk] {
        var asks: [PermissionAsk] = []
        var seen = Set<String>()
        func add(_ ask: PermissionAsk) { if seen.insert(ask.subject).inserted { asks.append(ask) } }
        let text = output
        for match in matches(#"deny network-outbound ([A-Za-z0-9.-]+)(?::\d+)?"#, in: text) {
            add(blockedDomain(match, command: command))
        }
        for pattern in [#"deny file-write[^ ]* (/[^\s"'`]+)"#, #"[Oo]peration not permitted: (/[^\s"'`]+)"#,
                        #"(/[^\s:"'`]+): [Oo]peration not permitted"#, #"[Rr]ead-only file system: (/[^\s"'`]+)"#] {
            for path in matches(pattern, in: text) {
                let url = URL(fileURLWithPath: path).standardizedFileURL
                let folder = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
                guard folder.pathComponents.count > 2 else { continue }
                add(PermissionAsk(kind: .blocked, tool: "folder", title: "Blocked: writing outside the workspace",
                                  subject: folder.path, reason: "The sandbox stopped a write to \(path).",
                                  full: command.map { "Command:\n\($0)\n\nOutput:\n\(output)" } ?? output,
                                  suggestion: PermissionRule(kind: .folder, value: folder.path, write: true)))
            }
        }
        for host in matches(#"Could not resolve host: ([A-Za-z0-9.-]+)"#, in: text) + matches(#"Failed to connect to ([A-Za-z0-9.-]+)"#, in: text) {
            add(blockedDomain(host, command: command))
        }
        if asks.isEmpty, text.range(of: #"nodename nor servname|Temporary failure in name resolution|getaddrinfo"#, options: .regularExpression) != nil,
           let command, let host = matches(#"https?://([A-Za-z0-9.-]+)"#, in: command).first {
            add(blockedDomain(host, command: command))
        }
        return asks.map { ask in
            var ask = ask
            if ask.full == output, let command { ask.full = "Command:\n\(command)\n\nOutput:\n\(output)" }
            return ask
        }
    }

    private static func blockedDomain(_ host: String, command: String?) -> PermissionAsk {
        let host = host.lowercased()
        return PermissionAsk(kind: .blocked, tool: "domain", title: "Blocked: network access", subject: host,
                             reason: "The sandbox has no network access to \(host).", full: command ?? host,
                             suggestion: PermissionRule(kind: .domain, value: host))
    }

    /// A Claude Code `permission_denials` entry that never reached a card.
    static func denied(tool: String, input: [String: Any], root: URL?) -> PermissionAsk {
        var ask = ask(tool: tool, input: input, root: root)
        ask.kind = .blocked
        ask.title = "Blocked: " + ask.title.prefix(1).lowercased() + ask.title.dropFirst()
        ask.reason = "Claude Code denied it without asking (a rule or a mode it can’t override from here)."
        return ask
    }

    private static func matches(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap { match in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[range]).trimmingCharacters(in: CharacterSet(charactersIn: ".,;)"))
        }
    }
}
