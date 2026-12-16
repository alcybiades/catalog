import Foundation

/// Plain-language words for what an agent is doing, for the chat's status
/// row ("Reading Hero.md…"), the details popover's steps and a finished
/// turn's footer. Pure (Foundation only, tested alone in
/// `Support/QuietChatTests`): a tool's name and input in, a phrase out. No
/// code, no full paths; the exact command or input is `technical(…)`, shown
/// only behind a step's disclosure. See docs/multi-agent.md ("Quiet chat").
enum AgentHeadline {
    /// Catalog's own MCP servers, as the CLIs name them (`mcp__<key>__<tool>`).
    /// Kept in step with `AgentWindowTools.windowServerKey`, `NoteTableTools.serverKey`
    /// and `AgentPermissionRun.serverKey` (a workspace test checks).
    static let editorServer = "catalog-editor"
    static let notesServer = "catalog-notes"
    static let permissionsServer = "catalog-permissions"

    /// What a step is doing, as a present participle without the trailing
    /// "…": "Reading Hero.md", "Running tests", "Looking at the timeline",
    /// "Krea · Generate image". Nil when it isn't worth saying (loading
    /// tools, the permission handler): the row keeps what it showed.
    /// `servers` maps MCP server keys to display names.
    static func headline(tool: String, input: [String: Any], servers: [String: String] = [:]) -> String? {
        if tool.hasPrefix("mcp__") {
            let parts = tool.dropFirst(5).components(separatedBy: "__")
            let server = parts.first ?? ""
            let name = parts.dropFirst().joined(separator: "__")
            switch server {
            case permissionsServer: return name == "request_access" ? access(input) : nil
            case editorServer: return editor(name, input) ?? humanized(name)
            case notesServer: return tables(name, input) ?? humanized(name)
            default:
                let display = servers[server] ?? humanized(server)
                return name.isEmpty ? "Using \(display)" : "\(display) · \(humanized(name))"
            }
        }
        if let line = editor(tool, input) ?? tables(tool, input) { return line }
        let path = (input["file_path"] ?? input["path"] ?? input["notebook_path"]) as? String
        let file = path.map(fileName)
        switch tool {
        // Claude Code
        case "Read", "NotebookRead": return "Reading " + (file ?? "a file")
        case "Write": return "Writing " + (file ?? "a file")
        case "Edit", "MultiEdit", "NotebookEdit": return "Editing " + (file ?? "a file")
        case "Bash":
            if let description = (input["description"] as? String).flatMap(participle(fromDescription:)) { return description }
            return shell(input["command"] as? String ?? "")
        case "BashOutput": return "Checking on a command"
        case "KillShell", "KillBash": return "Stopping a command"
        case "Glob": return "Finding files"
        case "Grep": return "Searching " + (path.map(fileName).map { $0 == "." ? "the workspace" : $0 } ?? "the workspace")
        case "LS": return "Looking through " + (path.map(fileName) ?? "the folder")
        case "WebFetch": return "Reading " + ((input["url"] as? String).flatMap(host) ?? "a web page")
        case "WebSearch": return "Searching the web"
        case "TodoWrite": return "Planning the work"
        case "Task", "Agent":
            return (input["description"] as? String).flatMap(participle(fromDescription:)) ?? "Working with a helper"
        case "Skill": return (input["skill"] as? String ?? input["command"] as? String).map { "Using " + humanized($0) } ?? "Using a skill"
        case "SlashCommand": return "Running a command"
        case "ExitPlanMode", "EnterPlanMode": return "Planning the work"
        case "ListMcpResourcesTool", "ReadMcpResourceTool": return "Reading resources"
        case "AskUserQuestion": return "Asking you a question"
        case "ToolSearch": return nil
        // Codex
        case "command_execution": return shell(input["command"] as? String ?? "")
        case "file_change":
            let paths = input["paths"] as? [String] ?? []
            return "Editing " + (paths.count == 1 ? fileName(paths[0]) : paths.isEmpty ? "files" : "\(paths.count) files")
        case "web_search": return "Searching the web"
        // The Claude API's file tools (AgentTools)
        case "list_directory": return "Looking through " + (file.map { $0 == "." ? "the folder" : $0 } ?? "the folder")
        case "read_file": return "Reading " + (file ?? "a file")
        case "search_files": return "Searching " + (file.map { $0 == "." ? "the workspace" : $0 } ?? "the workspace")
        case "write_file": return "Writing " + (file ?? "a file")
        case "edit_file": return "Editing " + (file ?? "a file")
        case "create_folder": return "Creating " + (file ?? "a folder")
        case "move_file": return "Moving " + ((input["from"] as? String).map(fileName) ?? "a file")
        case "open_file": return "Opening " + (file ?? "a file")
        case "read_wikipedia_article":
            return (input["title"] as? String).map { "Reading “\($0)” on Wikipedia" } ?? "Reading Wikipedia"
        case "quote_wikipedia_section":
            return (input["title"] as? String).map { "Quoting “\($0)”" } ?? "Quoting Wikipedia"
        case "request_access": return access(input)
        case "approve": return nil
        default: return humanized(tool)
        }
    }

    // MARK: Catalog's tools

    /// The video editor's tools (`EditorAgentTools`), by bare name.
    static func editor(_ tool: String, _ input: [String: Any]) -> String? {
        switch tool {
        case "editor_get": return "Looking at the timeline"
        case "editor_apply":
            if input["undo"] as? Bool == true { return "Undoing the last edit" }
            if input["dryRun"] as? Bool == true { return "Trying an edit" }
            return "Editing the timeline"
        case "editor_media":
            switch input["action"] as? String ?? "list" {
            case "import": return "Adding media"
            case "probe": return "Checking a media file"
            default: return "Looking at the media"
            }
        case "editor_view": return input["count"] != nil ? "Looking through the video" : "Looking at a frame"
        case "editor_playback":
            switch input["action"] as? String ?? "state" {
            case "play": return "Playing the video"
            case "pause": return "Pausing the video"
            case "seek": return "Moving the playhead"
            case "select": return "Selecting clips"
            case "reveal": return "Showing clips"
            default: return "Checking playback"
            }
        case "editor_export":
            switch input["action"] as? String ?? "start" {
            case "status": return "Checking the export"
            case "cancel": return "Cancelling the export"
            default: return "Exporting the video"
            }
        case "editor_handoff":
            switch input["action"] as? String ?? "export" {
            case "reveal": return "Finding the clips"
            case "preview": return "Preparing a handoff"
            default:
                switch (input["app"] as? String ?? "").lowercased() {
                case "resolve": return "Sending the timeline to DaVinci Resolve"
                case "finalcutpro": return "Sending the timeline to Final Cut Pro"
                default: return "Exporting the timeline"
                }
            }
        default: return nil
        }
    }

    /// The table tools on notes and spreadsheets (`NoteTableTools`), by bare name.
    static func tables(_ tool: String, _ input: [String: Any]) -> String? {
        let path = input["path"] as? String
        let file = path.map(fileName)
        let sheet = path.map { ["csv", "tsv", "xlsx", "xls", "numbers"].contains(($0 as NSString).pathExtension.lowercased()) } ?? false
        switch tool {
        case "tables_list": return sheet ? "Opening \(file!)" : "Looking at the tables in \(file ?? "the note")"
        case "tables_read": return sheet ? "Reading \(file!)" : "Reading a table in \(file ?? "the note")"
        case "tables_edit":
            if input["dryRun"] as? Bool == true { return "Trying a table edit" }
            return sheet ? "Editing \(file!)" : "Editing the tables in \(file ?? "the note")"
        default: return nil
        }
    }

    /// `request_access`: a folder or a domain.
    private static func access(_ input: [String: Any]) -> String {
        if let domain = input["domain"] as? String, !domain.isEmpty { return "Asking to reach " + (host(domain) ?? domain) }
        if let path = input["path"] as? String, !path.isEmpty { return "Asking for access to " + fileName(path) }
        return "Asking for access"
    }

    // MARK: Shell commands

    /// A command without a description, by its program: what a person
    /// would call it. Codex never describes its commands.
    static func shell(_ command: String) -> String {
        let words = firstCommand(command)
        guard let program = words.first.map({ ($0 as NSString).lastPathComponent }) else { return "Running a command" }
        let rest = Array(words.dropFirst())
        let arguments = rest.filter { !$0.hasPrefix("-") }
        func target() -> String? { arguments.last.map(fileName) }
        switch program {
        case "cat", "head", "tail", "less", "more", "nl", "bat", "wc":
            return target().map { "Reading " + $0 } ?? "Reading a file"
        case "sed" where rest.contains("-n"):
            return arguments.count > 1 ? "Reading " + fileName(arguments.last!) : "Reading a file"
        case "rg", "grep", "ag", "ack", "git-grep": return "Searching the workspace"
        case "find", "fd", "locate", "mdfind": return "Finding files"
        case "ls", "tree", "du": return "Looking through " + (target().map { $0 == "." ? "the folder" : $0 } ?? "the folder")
        case "pytest", "jest", "vitest", "rspec": return "Running tests"
        case "git":
            switch arguments.first {
            case "status", "diff", "log", "show", "blame": return "Checking changes"
            case "commit": return "Committing changes"
            case "add": return "Staging changes"
            case "push": return "Pushing changes"
            case "pull", "fetch": return "Fetching changes"
            case "checkout", "switch", "branch": return "Switching branches"
            default: return "Running git"
            }
        case "make", "swift", "cargo", "go", "npm", "pnpm", "yarn", "bun", "xcodebuild", "gradle", "mvn":
            let joined = arguments.joined(separator: " ")
            if joined.contains("test") || program == "xcodebuild" && joined.contains("test") { return "Running tests" }
            if joined.contains("build") || program == "make" && arguments.isEmpty || joined.hasPrefix("app") { return "Building" }
            if ["install", "i", "add", "ci"].contains(arguments.first ?? "") { return "Installing packages" }
            return "Running a command"
        case "mkdir": return "Creating " + (target() ?? "a folder")
        case "mv": return "Moving " + (arguments.first.map(fileName) ?? "files")
        case "cp": return "Copying " + (arguments.first.map(fileName) ?? "files")
        case "rm": return "Removing " + (arguments.count == 1 ? fileName(arguments[0]) : "files")
        case "touch": return "Creating " + (target() ?? "a file")
        case "curl", "wget": return "Reading " + (arguments.compactMap(host).first ?? "a web page")
        case "python", "python3", "node", "ruby", "perl", "swift-run", "deno": return "Running a script"
        case "open": return "Opening " + (target() ?? "a file")
        case "echo", "printf", "true", "pwd", "cd": return "Running a command"
        default: return "Running a command"
        }
    }

    /// The words of the first simple command, after `cd …&&`, env
    /// assignments and a shell wrapper.
    static func firstCommand(_ command: String) -> [String] {
        var text = command.trimmingCharacters(in: .whitespacesAndNewlines)
        // `/bin/zsh -lc "…"` (Codex) or `bash -c '…'`.
        if let match = text.range(of: #"^(?:/[\w/]+/)?(?:ba|z)?sh -l?c (["'])([\s\S]*)\1$"#, options: .regularExpression) {
            let inner = text[match]
            if let quote = inner.firstIndex(where: { $0 == "\"" || $0 == "'" }) {
                text = String(inner[inner.index(after: quote)..<inner.index(before: inner.endIndex)])
            }
        }
        var segments = text.components(separatedBy: CharacterSet(charactersIn: ";|&\n")).map { $0.trimmingCharacters(in: .whitespaces) }
        segments.removeAll { $0.isEmpty || $0.hasPrefix("cd ") || $0 == "cd" }
        guard let first = segments.first else { return [] }
        var words = first.split(separator: " ").map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"'")) }
        while let word = words.first, word.contains("="), !word.hasPrefix("-"), !word.hasPrefix("/") { words.removeFirst() }
        if words.first == "sudo" || words.first == "env" || words.first == "time" { words.removeFirst() }
        // Redirections aren't arguments: `cat a.md 2>/dev/null` reads a.md.
        var kept: [String] = []
        var skipNext = false
        for word in words where !word.isEmpty {
            if skipNext { skipNext = false; continue }
            if [">", ">>", "<", "2>", "2>>", "&>", "1>"].contains(word) { skipNext = true; continue }
            if word.contains(">") || word.contains("<") { continue }
            kept.append(word)
        }
        return kept
    }

    // MARK: Words

    /// "Run the test suite" → "Running the test suite"; "Lists files" →
    /// "Listing files"; full paths become their last component. Nil when
    /// empty.
    static func participle(fromDescription description: String) -> String? {
        var text = description.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = text.last, ".:;".contains(last) { text.removeLast() }
        guard !text.isEmpty else { return nil }
        // No full paths: a path becomes its last component.
        text = text.split(separator: " ", omittingEmptySubsequences: false).map { word in
            let token = String(word)
            let trimmed = token.trimmingCharacters(in: CharacterSet(charactersIn: "`\"'()"))
            guard trimmed.hasPrefix("/") || trimmed.hasPrefix("~/") || trimmed.hasPrefix("./") || trimmed.hasPrefix("../") else {
                return token.replacingOccurrences(of: "`", with: "")
            }
            return fileName(trimmed)
        }.joined(separator: " ")
        var words = text.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true).map(String.init)
        guard let verb = words.first else { return nil }
        let lower = verb.lowercased()
        if lower.hasSuffix("ing") || verb.first?.isLetter == false {
            words[0] = verb.prefix(1).uppercased() + verb.dropFirst()
            return words.joined(separator: " ")
        }
        // "Lists files" (third person) → "List".
        var stem = lower
        if stem.hasSuffix("ies"), stem.count > 4 { stem = String(stem.dropLast(3)) + "y" }
        else if stem.hasSuffix("es"), ["ches", "shes", "sses", "xes", "zes"].contains(where: stem.hasSuffix) { stem = String(stem.dropLast(2)) }
        else if stem.hasSuffix("s"), !stem.hasSuffix("ss"), !stem.hasSuffix("us"), stem.count > 3 { stem = String(stem.dropLast()) }
        let ing = ingForm(stem)
        words[0] = ing.prefix(1).uppercased() + ing.dropFirst()
        return words.joined(separator: " ")
    }

    /// "run" → "running", "make" → "making", "list" → "listing".
    static func ingForm(_ verb: String) -> String {
        let verb = verb.lowercased()
        if let irregular = ["be": "being", "see": "seeing", "free": "freeing", "agree": "agreeing", "die": "dying", "lie": "lying",
                            "tie": "tying", "commit": "committing", "submit": "submitting", "admit": "admitting", "omit": "omitting",
                            "permit": "permitting", "begin": "beginning", "forget": "forgetting", "refer": "referring",
                            "prefer": "preferring", "control": "controlling", "patrol": "patrolling", "rerun": "rerunning",
                            "upload": "uploading", "download": "downloading", "visit": "visiting", "edit": "editing", "open": "opening",
                            "listen": "listening", "happen": "happening", "travel": "traveling", "cancel": "cancelling",
                            "label": "labelling", "model": "modelling", "fix": "fixing", "mix": "mixing", "show": "showing",
                            "view": "viewing", "play": "playing", "stay": "staying"][verb] {
            return irregular
        }
        if verb.hasSuffix("ie") { return String(verb.dropLast(2)) + "ying" }
        if verb.hasSuffix("e"), !verb.hasSuffix("ee"), !verb.hasSuffix("ye"), !verb.hasSuffix("oe"), verb.count > 2 {
            return String(verb.dropLast()) + "ing"
        }
        // One syllable ending consonant–vowel–consonant: double it (run, stop, plan).
        if verb.range(of: #"^[^aeiou]*[aeiou][bdgklmnprtv]$"#, options: .regularExpression) != nil, verb.count <= 5 {
            return verb + String(verb.last!) + "ing"
        }
        return verb + "ing"
    }

    /// A headline as a finished step: "Reading Hero.md" → "Read Hero.md",
    /// "Running tests" → "Ran tests", "Krea · Generate image" stays.
    static func pastTense(_ headline: String) -> String {
        let parts = headline.split(separator: " ", maxSplits: 1).map(String.init)
        guard let first = parts.first, first.hasSuffix("ing"), first.count > 4 else { return headline }
        let lower = first.lowercased()
        let irregular: [String: String] = [
            "reading": "read", "writing": "wrote", "running": "ran", "finding": "found", "making": "made", "building": "built",
            "getting": "got", "taking": "took", "setting": "set", "thinking": "thought", "undoing": "undid", "doing": "did",
            "seeing": "saw", "sending": "sent", "bringing": "brought", "choosing": "chose", "drawing": "drew", "giving": "gave",
            "keeping": "kept", "leaving": "left", "putting": "put", "saying": "said", "telling": "told", "rerunning": "reran",
            "being": "was", "beginning": "began", "forgetting": "forgot", "dying": "died", "lying": "lay", "tying": "tied",
            "fixing": "fixed", "mixing": "mixed", "seeking": "sought", "teaching": "taught", "buying": "bought",
            "rewriting": "rewrote", "hiding": "hid", "shutting": "shut", "cutting": "cut", "splitting": "split",
            "editing": "edited", "opening": "opened", "visiting": "visited", "listening": "listened", "pausing": "paused",
            "using": "used", "moving": "moved", "creating": "created", "removing": "removed", "preparing": "prepared",
            "trying": "tried", "copying": "copied", "applying": "applied", "playing": "played", "staying": "stayed",
            "quoting": "quoted", "staging": "staged", "cancelling": "cancelled", "exporting": "exported", "looking": "looked",
        ]
        var past: String
        if let word = irregular[lower] {
            past = word
        } else {
            let stem = String(lower.dropLast(3))
            if stem.hasSuffix("y"), let before = stem.dropLast().last, !"aeiou".contains(before) {
                past = String(stem.dropLast()) + "ied"
            } else if stem.hasSuffix("e") {
                past = stem + "d"
            } else {
                // Doubled consonants come back with -ed ("planning" → "planned"),
                // as does a dropped e ("generating" → "generated").
                past = stem + "ed"
            }
        }
        if first.first?.isUppercase == true { past = past.prefix(1).uppercased() + past.dropFirst() }
        return ([past] + parts.dropFirst()).joined(separator: " ")
    }

    /// "generate_image" / "generateImage" / "web-fetch" → "Generate image".
    static func humanized(_ name: String) -> String {
        var words: [String] = []
        var current = ""
        let characters = Array(name)
        for (index, character) in characters.enumerated() {
            let next = index + 1 < characters.count ? characters[index + 1] : nil
            if character == "_" || character == "-" || character == " " || character == "." {
                if !current.isEmpty { words.append(current); current = "" }
            } else if character.isUppercase, let last = current.last,
                      last.isLowercase || last.isUppercase && next?.isLowercase == true {
                // "readFile" → read|File; "MCPResource" → MCP|Resource.
                words.append(current)
                current = String(character)
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        guard !words.isEmpty else { return "Using a tool" }
        let sentence = words.enumerated().map { index, word in
            // Keep acronyms ("MCP", "URL"); lowercase the rest after the first.
            word.count > 1 && word == word.uppercased() ? word : index == 0 ? word.prefix(1).uppercased() + word.dropFirst().lowercased() : word.lowercased()
        }
        return sentence.joined(separator: " ")
    }

    /// The last component of a path ("notes/Hero.md" → "Hero.md"); "." stays.
    static func fileName(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: " /"))
        if trimmed.isEmpty { return path.hasPrefix("/") ? "/" : "." }
        if trimmed == "." || trimmed == "~" { return trimmed }
        return (trimmed as NSString).lastPathComponent
    }

    /// "https://www.example.com/a" → "example.com".
    static func host(_ text: String) -> String? {
        let candidate = text.contains("://") ? text : "https://" + text
        guard let host = URL(string: candidate)?.host(), host.contains(".") else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    // MARK: Details

    /// The exact command or input, for a step's disclosure in the details
    /// popover: a shell command as typed, otherwise the input as JSON.
    static func technical(tool: String, input: [String: Any]) -> String? {
        if tool == "Bash" || tool == "command_execution", let command = input["command"] as? String { return command }
        if tool == "file_change", let paths = input["paths"] as? [String] { return paths.joined(separator: "\n") }
        guard !input.isEmpty else { return nil }
        let shown = input.filter { $0.key != "description" || tool != "Bash" }
        return jsonText(shown, pretty: true)
    }

    /// The input as stored with the step: JSON, long strings shortened, so
    /// a saved chat stays small (a Write's whole file isn't kept).
    static func storedInput(_ input: [String: Any], limit: Int = 600) -> String? {
        guard !input.isEmpty else { return nil }
        func shorten(_ value: Any) -> Any {
            switch value {
            case let text as String: return text.count > limit ? String(text.prefix(limit)) + "…" : text
            case let array as [Any]: return array.prefix(50).map(shorten)
            case let object as [String: Any]: return object.mapValues(shorten)
            default: return value
            }
        }
        return jsonText(input.mapValues(shorten), pretty: false)
    }

    /// A stored input back as a dictionary.
    static func decodedInput(_ text: String?) -> [String: Any] {
        guard let data = text?.data(using: .utf8) else { return [:] }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }

    private static func jsonText(_ object: [String: Any], pretty: Bool) -> String? {
        var options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { options.insert(.prettyPrinted) }
        guard JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object, options: options) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// The files a step writes (relative or absolute, as given), and
    /// whether it creates rather than edits them.
    static func writes(tool: String, input: [String: Any]) -> (paths: [String], creates: Bool) {
        let path = (input["file_path"] ?? input["path"] ?? input["notebook_path"]) as? String
        switch tool {
        case "Write", "write_file": return (path.map { [$0] } ?? [], true)
        case "Edit", "MultiEdit", "NotebookEdit", "edit_file": return (path.map { [$0] } ?? [], false)
        case "file_change": return (input["paths"] as? [String] ?? [], false)
        default:
            if tool == "tables_edit" || tool.hasSuffix("__tables_edit"), input["dryRun"] as? Bool != true, let path { return ([path], false) }
            return ([], false)
        }
    }

    /// A label saved before steps had names (or a step without one) as a
    /// plain line and its technical part: "Ran `ls -la`" → ("Ran a
    /// command", "ls -la"); "Read notes/Hero.md" → ("Read Hero.md", nil).
    static func plain(label: String) -> (title: String, technical: String?) {
        var technical: String?
        var title = label
        if let open = label.firstIndex(of: "`"), let close = label[label.index(after: open)...].firstIndex(of: "`") {
            let code = String(label[label.index(after: open)..<close])
            technical = code
            if label.hasPrefix("Ran ") || label.hasPrefix("Running ") {
                title = pastTense(shell(code))
            } else {
                title = String(label[..<open]) + "a command" + String(label[label.index(after: close)...])
            }
        }
        // Paths: their last component.
        title = title.split(separator: " ", omittingEmptySubsequences: false).map { word in
            let token = String(word)
            return token.contains("/") && !token.contains("://") && !token.hasPrefix("…") ? fileName(token) : token
        }.joined(separator: " ")
        return (title.trimmingCharacters(in: .whitespaces), technical)
    }
}

/// The rule that keeps narration ("Let me check the file.") out of the
/// chat: a text segment followed by a tool call while still short is a
/// working note that goes into the steps; a longer one, one shown already,
/// and the last one of a turn are messages. A segment is held back for
/// `hold` seconds (or until it reaches `limit` characters) before it shows,
/// so a note never flashes in and out.
enum AgentNarration {
    /// Characters past which a segment is a message whatever follows.
    static let limit = 200
    /// How long a new segment waits for a tool call before it shows.
    static let hold: TimeInterval = 1.0

    /// What a pending segment of `length` characters becomes when a tool
    /// call follows it: a note (true) while short, else a message.
    static func isNoteWhenToolFollows(length: Int) -> Bool { length < limit }

    /// A segment saved without a decision (an older chat): a note when it
    /// is short, has text, and a tool step follows it in its turn.
    static func isNote(text: String, followedByTool: Bool) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return followedByTool && !trimmed.isEmpty && trimmed.count < limit
    }
}
