import Foundation

/// A chat as stored on disk: `Application Support/Catalog/Chats/<id>.json`
/// (a temporary folder in test mode). Each model session lives in a thread:
/// `generic` (the assistant without an agent profile), and one per agent,
/// keyed by the agent id's uuidString. Participants, the workspace, item
/// authors and message numbers, and threads' cursors and inboxes are
/// optional additions to schema 1, so files from before them still load.
struct ChatRecord: Codable, Equatable {
    static let schemaVersion = 1
    static let genericThread = "generic"

    var schema: Int = ChatRecord.schemaVersion
    var id: UUID
    /// `AgentBackend.storageValue`.
    var backend: String
    var lastActivity: Date
    var isUnread: Bool
    var items: [Item]
    var threads: [String: Thread]
    /// Agent ids, in the order added.
    var participants: [UUID]?
    /// The folder the agents live in, fixed by the first one added.
    var workspace: URL?

    struct Item: Codable, Equatable {
        var id: UUID
        /// "user", "assistant", "tool", "error" or "permission".
        var kind: String
        var text: String
        var detail: String?
        /// "running", "done" or "failed".
        var status: String
        var url: URL?
        var media: [Media]?
        /// The agent that wrote it; nil for the user and the generic assistant.
        var author: UUID?
        /// Its message's number in the chat's log, which cursors count.
        var seq: Int?
        /// A permission card's request (kind "permission").
        var permission: PermissionAsk? = nil
        // The quiet chat (docs/multi-agent.md), with iOS's names and types
        // (Sources/CatalogCore/Chat/ChatArchive.swift) so a chat reads on both:
        /// The agent turn it came from.
        var turn: UUID? = nil
        /// Tool steps: the tool's name and its input (JSON, long strings shortened).
        var tool: String? = nil
        var input: String? = nil
        /// How long its turn ran, in seconds.
        var elapsed: Double? = nil
        /// Mac only: a tool step's status-row headline.
        var headline: String? = nil
        /// Mac only: assistant text decided to be a message (false); a
        /// working note is saved as kind "note" instead.
        var narration: Bool? = nil
    }

    /// A working note's kind on disk (iOS's name for it).
    static let noteKind = "note"

    struct Media: Codable, Equatable {
        var url: URL
        /// "image" or "video".
        var kind: String
    }

    /// One model session: the CLI's session id (Claude Code, Codex), or the
    /// Messages API history (Claude API).
    struct Thread: Codable, Equatable {
        var cliSessionID: String?
        var history: [JSONValue]?
        /// How many messages it has read.
        var cursor: Int?
        /// Agents whose mentions wait for it.
        var inbox: [UUID]?
        /// The user cut off its last turn.
        var interrupted: Bool?
    }
}

/// Any JSON value, so the API history (built from JSON) round-trips.
enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }

    /// From a `JSONSerialization`-style value; anything else becomes null.
    init(_ any: Any) {
        switch any {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID():
            self = .bool(number.boolValue)
        case let number as NSNumber:
            let type = String(cString: number.objCType)
            self = type == "d" || type == "f" ? .double(number.doubleValue) : .int(number.intValue)
        case let string as String: self = .string(string)
        case let array as [Any]: self = .array(array.map(JSONValue.init))
        case let object as [String: Any]: self = .object(object.mapValues(JSONValue.init))
        default: self = .null
        }
    }

    /// Back to a `JSONSerialization`-style value.
    var any: Any {
        switch self {
        case .null: return NSNull()
        case .bool(let value): return value
        case .int(let value): return value
        case .double(let value): return value
        case .string(let value): return value
        case .array(let value): return value.map(\.any)
        case .object(let value): return value.mapValues(\.any)
        }
    }
}

/// Reads and writes chat files. Writes go to a background queue in order;
/// `waitForWrites()` blocks until they land (tests, quitting).
final class ChatArchive: @unchecked Sendable {
    /// Older chats beyond this many are deleted.
    static let maxChats = 200

    let directory: URL
    private let queue = DispatchQueue(label: "Catalog.ChatArchive", qos: .utility)

    init(directory: URL) {
        self.directory = directory
    }

    /// `Chats` in the app's support folder (a per-run temporary folder in test mode).
    static let standard = ChatArchive(directory: AppState.supportDirectory.appendingPathComponent("Chats", isDirectory: true))

    func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }

    static func encode(_ record: ChatRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(dateFormatter.string(from: date))
        }
        return try encoder.encode(record)
    }

    static func decode(_ data: Data) throws -> ChatRecord {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = dateFormatter.date(from: string) ?? ISO8601DateFormatter().date(from: string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Not an ISO 8601 date: \(string)")
        }
        return try decoder.decode(ChatRecord.self, from: data)
    }

    nonisolated(unsafe) private static let dateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    func save(_ record: ChatRecord) {
        guard let data = try? Self.encode(record) else { return }
        let directory = directory, url = url(for: record.id)
        queue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    func delete(_ id: UUID) {
        let url = url(for: id)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    func waitForWrites() { queue.sync {} }

    /// Every readable chat, most recently active first. Chats past
    /// `maxChats` are deleted; files from a newer schema are left alone.
    func loadAll() -> [ChatRecord] {
        waitForWrites()
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        var records: [ChatRecord] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file), let record = try? Self.decode(data),
                  record.schema <= ChatRecord.schemaVersion else { continue }
            records.append(record)
        }
        records.sort { $0.lastActivity > $1.lastActivity }
        if records.count > Self.maxChats {
            for record in records[Self.maxChats...] { delete(record.id) }
            records.removeSubrange(Self.maxChats...)
        }
        return records
    }
}

/// What the chat list shows for each chat.
enum ChatSummary {
    /// The last message, as plain text on one line: "You: " before the
    /// user's own, Markdown removed, cut to `limit` characters.
    static func preview(of items: [AgentConversation.Item], limit: Int = 140) -> String {
        guard let item = items.last(where: { ($0.kind == .user || $0.kind == .assistant) && !$0.isPass && $0.narration != true
            && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return "" }
        var text = plainText(item.text)
        if item.kind == .user { text = "You: " + text }
        return truncate(text, to: limit)
    }

    static func truncate(_ text: String, to limit: Int) -> String {
        guard text.count > limit else { return text }
        var cut = String(text.prefix(limit))
        // End on a word when one ends nearby.
        if let space = cut.lastIndex(of: " "), cut.distance(from: space, to: cut.endIndex) < 20 { cut = String(cut[..<space]) }
        return cut.trimmingCharacters(in: CharacterSet.whitespaces.union(.punctuationCharacters)) + "…"
    }

    private static let rules: [(NSRegularExpression, String)] = [
        (#"(?m)^\s*```.*$"#, ""),                       // code fences
        (#"!\[([^\]\n]*)\]\([^)\n]*\)"#, "$1"),          // images: their alt text
        (#"\[([^\]\n]*)\]\([^)\n]*\)"#, "$1"),           // links: their text
        (#"(?m)^\s{0,3}#{1,6}\s+"#, ""),                // headings
        (#"(?m)^\s*>\s?"#, ""),                         // quotes
        (#"(?m)^\s*(?:[-*+•]|\d+[.)])\s+"#, ""),         // list markers
        (#"(?m)^\s*\|?(?:\s*:?-{3,}:?\s*\|)+\s*:?-*:?\s*$"#, ""), // table rules
        (#"(\*\*|__)(?=\S)(.+?)(?<=\S)\1"#, "$2"),       // bold
        (#"(?<![\w*])([*_])(?=\S)(.+?)(?<=\S)\1(?![\w*])"#, "$2"), // italics
        (#"~~(.+?)~~"#, "$1"),                          // strikethrough
        (#"`+([^`]*)`+"#, "$1"),                        // code
        (#"\|"#, " "),                                   // table cells
    ].map { (try! NSRegularExpression(pattern: $0.0), $0.1) }

    /// Markdown reduced to its words, whitespace collapsed to single spaces.
    static func plainText(_ markdown: String) -> String {
        var text = markdown
        for (pattern, template) in rules {
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// "now", "5m", "3h" (today), "Yesterday", a weekday within the week,
    /// then a short date.
    static func relativeTime(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m" }
        if calendar.isDate(date, inSameDayAs: now) { return "\(Int(seconds / 3600))h" }
        let startOfToday = calendar.startOfDay(for: now)
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday), date >= yesterday { return "Yesterday" }
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = locale
        formatter.timeZone = calendar.timeZone
        if let weekAgo = calendar.date(byAdding: .day, value: -6, to: startOfToday), date >= weekAgo {
            formatter.setLocalizedDateFormatFromTemplate("EEE")
        } else if calendar.component(.year, from: date) == calendar.component(.year, from: now) {
            formatter.setLocalizedDateFormatFromTemplate("MMMd")
        } else {
            formatter.setLocalizedDateFormatFromTemplate("yMd")
        }
        return formatter.string(from: date)
    }
}

/// Recognizes a CLI saying the session it was asked to resume is gone
/// (deleted, expired, or from another folder), so a fresh one can start.
enum AgentCLISession {
    static func isMissing(_ message: String) -> Bool {
        // Claude Code: "No conversation found with session ID: …"
        // Codex: "thread/resume failed: no rollout found for thread id …"
        let lowered = message.lowercased()
        return lowered.contains("no conversation found with session id") || lowered.contains("no rollout found for thread")
    }
}
