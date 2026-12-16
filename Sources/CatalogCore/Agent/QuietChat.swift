import Foundation

// "Quiet chat": the pure rules behind agent chats that show only messages
// (docs/ios-agents.md, "Quiet chat"). An agent at work is one small live
// status indicator in the slot its next message will land in; its tool
// calls live only in a details view, reached from the agent's avatar. Nothing
// here knows about SwiftUI or UIKit, so the Mac's chat can adopt it as is.
//
// - `ActivityHeadline`: the row's one-line headline for a tool call.
// - `NarrationRule`: whether a text segment is a message or a working note.
// - `HeadlineHold`, `CrowdLine`, `AnnouncementThrottle`: timing rules.
// - `QuietTranscript`: which entries show, and which message each turn's work belongs to.
// - `WorkSummary`: one line summing up a turn's work (its details view).

// MARK: - Headlines

/// Plain-language, present-participle headlines for tool calls: "Reading
/// Hero.md…", "Searching the workspace…". No code, no full paths. nil means
/// there is nothing worth saying yet (the row shows dots).
public enum ActivityHeadline {
    /// The headline for a call to `tool` with `input` (which may still be
    /// empty while the call streams in). `place` names the folder the agent
    /// works in ("workspace" on the Mac, "folder" on the phone).
    public static func label(tool: String, input: [String: Any], place: String = "workspace") -> String? {
        let path = (input["path"] ?? input["file_path"] ?? input["notebook_path"]) as? String
        let name = path.flatMap(fileName)
        switch tool {
        // The phone's (and the Mac API backend's) file tools.
        case "list_directory", "LS":
            return name.map { "Looking in \($0)…" } ?? "Looking through the \(place)…"
        case "read_file", "Read":
            return "Reading \(name ?? "a file")…"
        case "search_files", "Grep", "Glob":
            return "Searching the \(place)…"
        case "write_file", "Write":
            return "Writing \(name ?? "a file")…"
        case "edit_file", "Edit", "MultiEdit", "NotebookEdit", "str_replace_based_edit_tool":
            return "Editing \(name ?? "a file")…"
        case "create_folder":
            return name.map { "Making the folder \($0)…" } ?? "Making a folder…"
        case "move_file":
            let from = (input["from"] as? String).flatMap(fileName)
            let to = input["to"] as? String
            let rename = (input["from"] as? String).map(parent) == to.map(parent)
            guard let from else { return "Moving a file…" }
            return rename ? "Renaming \(from)…" : "Moving \(from)…"
        case "delete_file":
            return "Deleting \(name ?? "a file")…"
        case "tables_list":
            return name.map { "Looking at the tables in \($0)…" } ?? "Looking at tables…"
        case "tables_read":
            return name.map { "Reading a table in \($0)…" } ?? "Reading a table…"
        case "tables_edit":
            return name.map { "Editing a table in \($0)…" } ?? "Editing a table…"
        // Claude Code and Codex.
        case "Bash", "shell", "exec_command", "command_execution", "local_shell":
            if let description = input["description"] as? String, let phrase = participlePhrase(description) {
                return phrase + "…"
            }
            return "Running a command…"
        case "BashOutput", "KillShell", "KillBash":
            return "Checking on a command…"
        case "WebSearch", "web_search", "web_search_call":
            return "Searching the web…"
        case "WebFetch", "web_fetch":
            if let raw = input["url"] as? String, let host = URL(string: raw)?.host() {
                return "Reading \(host.hasPrefix("www.") ? String(host.dropFirst(4)) : host)…"
            }
            return "Reading a web page…"
        case "Task", "Agent":
            return "Asking a helper…"
        case "apply_patch", "file_change":
            return "Editing files…"
        case "TodoWrite", "ExitPlanMode", "think":
            return nil   // planning is thinking: dots
        // Catalog's own tools on the Mac.
        case "open_file":
            return "Opening \(name ?? "a file")…"
        case "read_wikipedia_article":
            return (input["title"] as? String).map { "Reading “\($0)” on Wikipedia…" } ?? "Reading Wikipedia…"
        case "quote_wikipedia_section":
            return "Quoting Wikipedia…"
        case "request_access":
            return "Asking for access…"
        case "editor_get", "editor_view", "editor_media":
            return "Looking at the timeline…"
        case "editor_apply":
            return "Editing the timeline…"
        case "editor_playback":
            return "Playing the timeline…"
        case "editor_export":
            return "Exporting the video…"
        case "editor_handoff":
            return "Handing the project off…"
        default:
            if tool.hasPrefix("mcp__") {
                let parts = tool.dropFirst(5).components(separatedBy: "__")
                if parts.count >= 2 {
                    return "\(humanized(parts[0], capitalizeWords: true)) · \(humanized(parts.dropFirst().joined(separator: "_")))…"
                }
            }
            return tool.isEmpty ? nil : humanized(tool) + "…"
        }
    }

    /// The row's spoken form: "Lorekeeper is reading Hero.md" (VoiceOver).
    public static func spoken(name: String, headline: String?) -> String {
        guard let headline else { return "\(name) is working" }
        var text = headline.trimmingCharacters(in: .whitespaces)
        while text.hasSuffix("…") || text.hasSuffix(".") { text.removeLast() }
        let first = text.split(separator: " ").first.map(String.init) ?? ""
        if first.lowercased().hasSuffix("ing") {
            return "\(name) is " + first.lowercased() + text.dropFirst(first.count)
        }
        return "\(name) is working: \(text)"
    }

    static func fileName(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !trimmed.isEmpty, trimmed != "." else { return nil }
        return trimmed.split(separator: "/").last.map(String.init)
    }

    static func parent(_ path: String) -> String {
        let parent = (path as NSString).deletingLastPathComponent
        return parent.isEmpty ? "." : parent
    }

    /// "fetch_weather" → "Fetch weather"; "createIssue" → "Create issue".
    static func humanized(_ name: String, capitalizeWords: Bool = false) -> String {
        var words: [String] = []
        var current = ""
        for character in name {
            if character == "_" || character == "-" || character == " " || character == "." {
                if !current.isEmpty { words.append(current) }
                current = ""
            } else if character.isUppercase, let last = current.last, last.isLowercase {
                words.append(current)
                current = String(character)
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { words.append(current) }
        guard !words.isEmpty else { return name }
        return words.enumerated().map { index, word in
            let lower = word == word.uppercased() && word.count > 1 ? word : word.lowercased()
            return index == 0 || capitalizeWords ? lower.prefix(1).uppercased() + lower.dropFirst() : lower
        }.joined(separator: " ")
    }

    /// A command's own description as a headline: "Run tests" → "Running
    /// tests". One line, no trailing period.
    static func participlePhrase(_ description: String) -> String? {
        var text = description.split(whereSeparator: \.isNewline).first.map(String.init)?
            .trimmingCharacters(in: .whitespaces) ?? ""
        while text.hasSuffix(".") || text.hasSuffix("…") { text.removeLast() }
        guard !text.isEmpty else { return nil }
        let words = text.split(separator: " ", maxSplits: 1).map(String.init)
        let verb = participle(words[0])
        let head = verb.prefix(1).uppercased() + verb.dropFirst()
        return words.count > 1 ? head + " " + words[1] : head
    }

    /// "Run" → "running", "Make" → "making", "List" → "listing".
    static func participle(_ verb: String) -> String {
        let word = verb.lowercased()
        guard word.count > 1, word.allSatisfy(\.isLetter), !word.hasSuffix("ing") else { return verb }
        let vowels: Set<Character> = ["a", "e", "i", "o", "u"]
        let chars = Array(word)
        if word.hasSuffix("ie") { return String(chars.dropLast(2)) + "ying" }
        if word.hasSuffix("e"), !word.hasSuffix("ee"), !word.hasSuffix("ye"), !word.hasSuffix("oe") {
            return String(chars.dropLast()) + "ing"
        }
        // One-syllable consonant-vowel-consonant: run → running, stop → stopping.
        let vowelCount = chars.filter { vowels.contains($0) }.count
        if chars.count >= 3, vowelCount == 1, !vowels.contains(chars[chars.count - 1]), vowels.contains(chars[chars.count - 2]),
           !vowels.contains(chars[chars.count - 3]), !"wxy".contains(chars[chars.count - 1]) {
            return word + String(chars[chars.count - 1]) + "ing"
        }
        return word + "ing"
    }
}

// MARK: - Narration

/// Agents write text between tool calls ("Let me check the file."). A short
/// segment followed straight away by a tool call is a working note: it goes
/// to the steps, not the transcript. A just-started segment is held briefly
/// so narration never flashes in and out; the decision is made before it
/// is ever shown and never changes once made.
public enum NarrationRule {
    /// How long a new segment is held before it shows anyway.
    public static let hold: TimeInterval = 1.0
    /// Segments this long or longer are always messages.
    public static let noteLimit = 200

    public enum Decision: Equatable, Sendable {
        /// Not shown yet; decide again later.
        case holding
        case message
        case note
    }

    /// The decision for a segment still being held. `toolFollows`: a tool
    /// call started right after it; `turnEnded`: it is the turn's last segment.
    public static func decide(length: Int, age: TimeInterval, toolFollows: Bool, turnEnded: Bool) -> Decision {
        if length >= noteLimit { return .message }
        if toolFollows { return .note }
        if turnEnded || age >= hold { return .message }
        return .holding
    }
}

// MARK: - Timing

/// Each headline stays at least `minimum` seconds before the next replaces
/// it, so fast tool calls don't strobe. Going from dots to a first headline,
/// or back to dots, is immediate.
public struct HeadlineHold: Equatable, Sendable {
    public static let minimum: TimeInterval = 0.8
    /// nil: dots.
    public private(set) var shown: String?
    public private(set) var shownAt: Date
    public private(set) var waiting: String?

    public init(now: Date = Date()) {
        shownAt = now
    }

    /// Offers the latest headline. Returns when to call `tick` if it has to
    /// wait its turn.
    @discardableResult
    public mutating func propose(_ headline: String?, at now: Date) -> Date? {
        guard let headline else { reset(at: now); return nil }
        guard headline != shown else { waiting = nil; return nil }
        if shown == nil || now.timeIntervalSince(shownAt) >= Self.minimum {
            show(headline, at: now)
            return nil
        }
        waiting = headline
        return shownAt.addingTimeInterval(Self.minimum)
    }

    /// Shows the waiting headline once its predecessor has had its time.
    @discardableResult
    public mutating func tick(at now: Date) -> Date? {
        guard let waiting else { return nil }
        return propose(waiting, at: now)
    }

    /// The same step, said more precisely now its input has streamed in
    /// ("Reading a file…" → "Reading Hero.md…"): replaced in place, keeping
    /// its time on screen.
    public mutating func refine(_ headline: String) {
        guard shown != nil else { return }
        shown = headline
        waiting = nil
    }

    /// Back to dots (a new turn, or the person interrupted).
    public mutating func reset(at now: Date) {
        shown = nil
        waiting = nil
        shownAt = now
    }

    private mutating func show(_ headline: String, at now: Date) {
        shown = headline
        shownAt = now
        waiting = nil
    }
}

/// With three or more agents working, one crowd row stands in for their
/// rows: "3 agents are working…", over a line that follows whichever agent
/// changed most recently, each line held at least `minimum` seconds.
public struct CrowdLine: Equatable, Sendable {
    public static let threshold = 3
    public static let minimum: TimeInterval = 3

    public struct Candidate: Equatable, Sendable {
        public var id: String
        public var name: String
        /// nil: still at dots.
        public var headline: String?
        public var changed: Date
        public init(id: String, name: String, headline: String?, changed: Date) {
            self.id = id
            self.name = name
            self.headline = headline
            self.changed = changed
        }
        /// "Lorekeeper: Reading Hero.md…"
        public var line: String { "\(name): \(headline ?? "Working…")" }
    }

    public private(set) var shown: Candidate?
    public private(set) var shownAt = Date.distantPast

    public init() {}

    public static func collapses(_ working: Int) -> Bool { working >= threshold }

    /// "3 agents are working…"
    public static func title(_ count: Int) -> String { "\(count) agents are working…" }

    /// Follows the most recent change among `working`. Returns when to call
    /// again if the current line is still being held.
    @discardableResult
    public mutating func update(_ working: [Candidate], at now: Date) -> Date? {
        guard let latest = working.max(by: { $0.changed < $1.changed }) else {
            shown = nil
            return nil
        }
        // Whoever is shown stopped working: replace them now.
        guard let current = shown, let still = working.first(where: { $0.id == current.id }) else {
            shown = latest
            shownAt = now
            return nil
        }
        let next = latest.changed > still.changed ? latest : still
        if next.id == current.id && next.headline == current.headline { return nil }
        if now.timeIntervalSince(shownAt) >= Self.minimum {
            shown = next
            shownAt = now
            return nil
        }
        return shownAt.addingTimeInterval(Self.minimum)
    }
}

/// VoiceOver hears about a working agent at most every `minimum` seconds.
public struct AnnouncementThrottle: Equatable, Sendable {
    public static let minimum: TimeInterval = 10
    public private(set) var last: Date?
    public private(set) var lastText: String?

    public init() {}

    public mutating func shouldAnnounce(_ text: String, at now: Date) -> Bool {
        guard text != lastText else { return false }
        if let last, now.timeIntervalSince(last) < Self.minimum { return false }
        last = now
        lastText = text
        return true
    }
}

// MARK: - Transcript

/// What the transcript shows: only messages, the person's messages,
/// permission cards and failure notes. Steps (tool calls) and working notes
/// never show inline; each turn's work is attached to a message of that
/// agent, where its details view finds it (tap the agent's avatar).
public enum QuietTranscript {
    public struct Entry: Equatable, Sendable {
        public enum Kind: Equatable, Sendable {
            case user, message, step, note, permission, failure
        }
        public var id: UUID
        public var kind: Kind
        /// The agent (nil: the user or the generic assistant).
        public var author: UUID?
        /// The turn it came from; nil in chats saved before turns were recorded.
        public var turn: UUID?
        /// Its message number in the chat's log.
        public var seq: Int?

        public init(id: UUID, kind: Kind, author: UUID?, turn: UUID? = nil, seq: Int? = nil) {
            self.id = id
            self.kind = kind
            self.author = author
            self.turn = turn
            self.seq = seq
        }
    }

    public struct Layout: Equatable, Sendable {
        /// The entries that show, in order.
        public var rows: [UUID] = []
        /// A message → the steps and working notes of the turn it ends (and
        /// of any of its author's turns that did work but said nothing), in order.
        public var work: [UUID: [UUID]] = [:]
        /// Every step, note and message → its turn's key (the recorded turn,
        /// or one inferred for old chats).
        public var groups: [UUID: String] = [:]
    }

    /// Lays out `entries` (in transcript order). Turns in `live` are still
    /// running: their steps belong to the status indicator until they end.
    public static func layout(_ entries: [Entry], live: Set<UUID> = []) -> Layout {
        var layout = Layout()
        struct Group {
            var turn: UUID?
            var author: UUID?
            var steps: [UUID] = []
            var hasStep = false
            var messages: [UUID] = []
            var lastSeq: Int?
        }
        var groups: [String: Group] = [:]
        var order: [String] = []
        // Chats saved before turns were recorded: per author, the run since the user last wrote.
        var open: [String: String] = [:]
        var counter = 0

        func authorKey(_ author: UUID?) -> String { author?.uuidString ?? "assistant" }
        func group(for entry: Entry) -> String {
            counter += 1
            let key = entry.turn?.uuidString ?? "legacy-\(counter)"
            if groups[key] == nil {
                groups[key] = Group(turn: entry.turn, author: entry.author)
                order.append(key)
            }
            return key
        }

        for entry in entries {
            switch entry.kind {
            case .user:
                open.removeAll()
                layout.rows.append(entry.id)
            case .permission, .failure:
                layout.rows.append(entry.id)
            case .step, .note, .message:
                if entry.kind == .message { layout.rows.append(entry.id) }
                let key: String
                if entry.turn != nil {
                    key = group(for: entry)
                } else {
                    let who = authorKey(entry.author)
                    if let current = open[who], let existing = groups[current] {
                        let continues = existing.messages.isEmpty
                            || (entry.kind == .message && entry.seq != nil && entry.seq == existing.lastSeq)
                        key = continues ? current : group(for: entry)
                    } else {
                        key = group(for: entry)
                    }
                    open[who] = key
                }
                layout.groups[entry.id] = key
                if entry.kind == .message {
                    groups[key]?.messages.append(entry.id)
                    groups[key]?.lastSeq = entry.seq
                } else {
                    groups[key]?.steps.append(entry.id)
                    if entry.kind == .step { groups[key]?.hasStep = true }
                }
            }
        }

        // Each finished turn's work goes to its last message; a turn that
        // said nothing lends its work to its author's next message, else
        // the one before (so nothing it changed becomes unreachable).
        var orphans: [String: [UUID]] = [:]
        var lastMessage: [String: UUID] = [:]
        for key in order {
            guard let group = groups[key] else { continue }
            if let turn = group.turn, live.contains(turn) { continue }
            let who = authorKey(group.author)
            let steps = group.hasStep ? group.steps : []
            if let last = group.messages.last {
                let work = (orphans.removeValue(forKey: who) ?? []) + steps
                if !work.isEmpty { layout.work[last] = work }
                lastMessage[who] = last
            } else if !steps.isEmpty {
                orphans[who, default: []] += steps
            }
        }
        for (who, steps) in orphans {
            guard let previous = lastMessage[who] else { continue }
            layout.work[previous, default: []] += steps
        }
        return layout
    }
}

// MARK: - Work summary

/// One line summing up a turn's work, at the top of its details view:
/// "Edited Hero.md and Notes.md · 48s", "12 steps · 1m 05s".
public struct WorkSummary: Equatable, Sendable {
    public struct Step: Equatable, Sendable {
        /// A file the step changed (relative path), and how.
        public var changed: String?
        public var change: Change?
        public var failed: Bool

        public enum Change: String, Sendable { case created, edited, moved }

        public init(changed: String? = nil, change: Change? = nil, failed: Bool = false) {
            self.changed = changed
            self.change = change
            self.failed = failed
        }
    }

    /// "Edited", "Created", "Moved"; nil when nothing changed.
    public var verb: String?
    /// The changed files' paths, as many as the line names.
    public var files: [String]
    /// Changed files not named ("and 2 more").
    public var more: Int
    public var steps: Int
    public var elapsed: TimeInterval?

    /// nil for a turn without steps.
    public static func make(_ steps: [Step], elapsed: TimeInterval?) -> WorkSummary? {
        guard !steps.isEmpty else { return nil }
        var paths: [String] = []
        var kinds: Set<Step.Change> = []
        for step in steps where !step.failed {
            guard let path = step.changed else { continue }
            if !paths.contains(path) { paths.append(path) }
            if let change = step.change { kinds.insert(change) }
        }
        let verb: String? = paths.isEmpty ? nil
            : kinds == [.created] ? "Created" : kinds == [.moved] ? "Moved" : "Edited"
        let named = paths.count > 3 ? Array(paths.prefix(2)) : paths
        return WorkSummary(verb: verb, files: named, more: paths.count - named.count, steps: steps.count, elapsed: elapsed)
    }

    /// The line as text, file names by their last component.
    public var text: String {
        var parts: [String] = []
        for piece in pieces { parts.append(piece.text) }
        return parts.joined()
    }

    /// The line in pieces, so a view can make the file names tappable.
    public var pieces: [(text: String, file: String?)] {
        var result: [(String, String?)] = []
        if let verb {
            result.append((verb + " ", nil))
            let names = files.map { ($0 as NSString).lastPathComponent }
            for (index, file) in files.enumerated() {
                if index > 0 {
                    let last = index == files.count - 1 && more == 0
                    result.append((last ? " and " : ", ", nil))
                }
                result.append((names[index], file))
            }
            if more > 0 { result.append((" and \(more) more", nil)) }
        } else {
            result.append(("\(steps) step\(steps == 1 ? "" : "s")", nil))
        }
        if let elapsed { result.append((" · " + Self.duration(elapsed), nil)) }
        return result
    }

    /// "48s", "1m 05s", "1h 02m".
    public static func duration(_ seconds: TimeInterval) -> String {
        let total = max(1, Int(seconds.rounded()))
        if total < 60 { return "\(total)s" }
        if total < 3600 { return String(format: "%dm %02ds", total / 60, total % 60) }
        return String(format: "%dh %02dm", total / 3600, (total % 3600) / 60)
    }

    /// The details view's clock: "0:07", "12:30", "1:02:03".
    public static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60) }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Failures

public enum QuietFailure {
    /// "Lorekeeper couldn't finish: you're offline. …" (no stack traces).
    public static func note(name: String, reason: String) -> String {
        var reason = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let first = reason.split(separator: " ").first.map(String.init) ?? ""
        let lowercased: Set<String> = ["You're", "You", "Your", "The", "This", "That", "It", "There", "Too", "Something", "Stopped", "No"]
        if lowercased.contains(first) { reason = first.lowercased() + reason.dropFirst(first.count) }
        return reason.isEmpty ? "\(name) couldn't finish." : "\(name) couldn't finish: \(reason)"
    }
}
