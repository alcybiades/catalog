import Foundation

// Adapted from Sources/Catalog/Agent/ChatArchive.swift. The on-disk format
// (`ChatRecord`, schema 1) is the Mac's, field for field, so a chat file
// written on one device reads on the other; iOS adds only the optional
// `model` (which Claude model the chat uses), which the Mac's decoder ignores.
// Later iOS additions, all optional and ignored by the Mac: `pinned` and
// `title` (chat list), `Item.change` (an agent's file change, for diff and
// undo), `Thread.suspended` (a turn iOS cut off), and for the quiet chat
// `Item.turn` / `tool` / `input` / `elapsed` and the item kind "note" (a
// working note: narration that folds into a turn's steps). `Item.permission` is the
// Mac's own field from its permission cards (PR #80).
// Not copied: `ChatArchive.standard` (Mac app paths), the CLI session
// helpers, and `ChatSummary.preview(of:)` (it takes the Mac's
// AgentConversation items; `preview(of:)` below takes records).

/// A chat as stored on disk: `<chats folder>/<id>.json`. Each model session
/// lives in a thread: `generic` (the assistant without an agent profile), and
/// one per agent, keyed by the agent id's uuidString.
public struct ChatRecord: Codable, Equatable, Sendable {
    public static let schemaVersion = 1
    public static let genericThread = "generic"
    /// `backend` for chats that run on the Messages API (the Mac's `AgentBackend.claudeAPI.storageValue`).
    public static let claudeAPIBackend = "claude-api"

    public var schema: Int = ChatRecord.schemaVersion
    public var id: UUID
    /// The Mac's `AgentBackend.storageValue` ("claude-api", "claude-code:opus", …).
    public var backend: String
    public var lastActivity: Date
    public var isUnread: Bool
    public var items: [Item]
    public var threads: [String: Thread]
    /// Agent ids, in the order added.
    public var participants: [UUID]?
    /// The folder the agents live in, fixed by the first one added.
    public var workspace: URL?
    /// iOS: the Claude model id this chat runs on.
    public var model: String?
    /// iOS: pinned to the top of the chat list.
    public var pinned: Bool?
    /// iOS: a name the user gave the chat (else it's titled by its first message).
    public var title: String?

    public init(id: UUID = UUID(), backend: String = ChatRecord.claudeAPIBackend, lastActivity: Date = Date(), isUnread: Bool = false,
                items: [Item] = [], threads: [String: Thread] = [:], participants: [UUID]? = nil, workspace: URL? = nil,
                model: String? = nil, pinned: Bool? = nil, title: String? = nil) {
        self.id = id
        self.backend = backend
        self.lastActivity = lastActivity
        self.isUnread = isUnread
        self.items = items
        self.threads = threads
        self.participants = participants
        self.workspace = workspace
        self.model = model
        self.pinned = pinned
        self.title = title
    }

    public struct Item: Codable, Equatable, Identifiable, Sendable {
        public var id: UUID
        /// "user", "assistant", "tool", "error" or "permission"; iOS adds "note".
        public var kind: String
        public var text: String
        public var detail: String?
        /// "running", "done" or "failed".
        public var status: String
        public var url: URL?
        public var media: [Media]?
        /// The agent that wrote it; nil for the user and the generic assistant.
        public var author: UUID?
        /// Its message's number in the chat's log, which cursors count.
        public var seq: Int?
        /// A permission card's request (kind "permission"; the Mac's field).
        public var permission: PermissionAsk?
        /// iOS: what a tool call changed (kind "tool").
        public var change: FileChange?
        /// iOS: the agent turn it came from (its steps belong to that turn's details).
        public var turn: UUID?
        /// iOS: a tool call's tool name and exact input (pretty JSON), for the details view.
        public var tool: String?
        public var input: String?
        /// iOS: how long its turn ran, in seconds.
        public var elapsed: Double?

        public init(id: UUID = UUID(), kind: String, text: String, detail: String? = nil, status: String = "done", url: URL? = nil,
                    media: [Media]? = nil, author: UUID? = nil, seq: Int? = nil, permission: PermissionAsk? = nil, change: FileChange? = nil,
                    turn: UUID? = nil, tool: String? = nil, input: String? = nil, elapsed: Double? = nil) {
            self.id = id
            self.kind = kind
            self.text = text
            self.detail = detail
            self.status = status
            self.url = url
            self.media = media
            self.author = author
            self.seq = seq
            self.permission = permission
            self.change = change
            self.turn = turn
            self.tool = tool
            self.input = input
            self.elapsed = elapsed
        }
    }

    public struct Media: Codable, Equatable, Sendable {
        public var url: URL
        /// "image", "video", "pdf", "model", "document" (the Mac's kinds); iOS adds "file".
        public var kind: String

        public init(url: URL, kind: String) {
            self.url = url
            self.kind = kind
        }
    }

    /// One model session: the CLI's session id (Mac only), or the Messages
    /// API history (Claude API).
    public struct Thread: Codable, Equatable, Sendable {
        public var cliSessionID: String?
        public var history: [JSONValue]?
        /// How many messages it has read.
        public var cursor: Int?
        /// Agents whose mentions wait for it.
        public var inbox: [UUID]?
        /// The user cut off its last turn.
        public var interrupted: Bool?
        /// iOS: the app was suspended mid-turn; the chat offers to continue.
        public var suspended: Bool?

        public init(cliSessionID: String? = nil, history: [JSONValue]? = nil, cursor: Int? = nil, inbox: [UUID]? = nil, interrupted: Bool? = nil,
                    suspended: Bool? = nil) {
            self.cliSessionID = cliSessionID
            self.history = history
            self.cursor = cursor
            self.inbox = inbox
            self.interrupted = interrupted
            self.suspended = suspended
        }
    }
}

/// Any JSON value, so the API history (built from JSON) round-trips.
public enum JSONValue: Codable, Equatable, Sendable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() { self = .null }
        else if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else if let value = try? container.decode(String.self) { self = .string(value) }
        else if let value = try? container.decode([JSONValue].self) { self = .array(value) }
        else { self = .object(try container.decode([String: JSONValue].self)) }
    }

    public func encode(to encoder: Encoder) throws {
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
    public init(_ any: Any) {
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
    public var any: Any {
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
/// `waitForWrites()` blocks until they land (tests, backgrounding).
public final class ChatArchive: @unchecked Sendable {
    /// Older chats beyond this many are deleted.
    public static let maxChats = 200

    public let directory: URL
    private let queue = DispatchQueue(label: "CatalogCore.ChatArchive", qos: .utility)

    public init(directory: URL) {
        self.directory = directory
    }

    public func url(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }

    public static func encode(_ record: ChatRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(dateFormatter.string(from: date))
        }
        return try encoder.encode(record)
    }

    public static func decode(_ data: Data) throws -> ChatRecord {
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

    public func save(_ record: ChatRecord) {
        guard let data = try? Self.encode(record) else { return }
        let directory = directory, url = url(for: record.id)
        queue.async {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    public func delete(_ id: UUID) {
        let url = url(for: id)
        queue.async { try? FileManager.default.removeItem(at: url) }
    }

    public func waitForWrites() { queue.sync {} }

    /// Every readable chat, most recently active first. Chats past
    /// `maxChats` are deleted; files from a newer schema are left alone.
    public func loadAll() -> [ChatRecord] {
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
public enum ChatSummary {
    /// The last message, as plain text on one line: "You: " before the
    /// user's own, Markdown removed, cut to `limit` characters.
    public static func preview(of items: [ChatRecord.Item], limit: Int = 140) -> String {
        guard let item = items.last(where: { ($0.kind == "user" || $0.kind == "assistant") && $0.text != "[[pass]]"
            && !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) else { return "" }
        var text = plainText(item.text)
        if item.kind == "user" { text = "You: " + text }
        return truncate(text, to: limit)
    }

    public static func truncate(_ text: String, to limit: Int) -> String {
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
    public static func plainText(_ markdown: String) -> String {
        var text = markdown
        for (pattern, template) in rules {
            text = pattern.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: template)
        }
        return text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// "now", "5m", "3h" (today), "Yesterday", a weekday within the week,
    /// then a short date.
    public static func relativeTime(_ date: Date, now: Date = Date(), calendar: Calendar = .current, locale: Locale = .current) -> String {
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
