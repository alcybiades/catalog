import Foundation

// Adapted from Sources/Catalog/Agent/AgentThread.swift (`AgentMentions`,
// `AgentTurnPrompt`) and AgentConversation.swift (`numbered`). Same rules as
// the Mac's group chats (docs/multi-agent.md, "Routing rules"); additions:
// `Reason.note`, a line saying why a turn continues (the app was suspended,
// a retry), as the Mac's permission branch adds for follow-ups.

/// @mentions of agents by name. Names may have spaces, so after each "@"
/// that starts a word the longest matching name wins, ignoring case and
/// diacritics, as long as it ends at a word boundary.
public enum AgentMentions {
    public struct Match: Equatable, Sendable {
        public let range: Range<String.Index>
        public let id: UUID
    }

    public static func matches(in text: String, among agents: [(id: UUID, name: String)]) -> [Match] {
        let candidates = agents.filter { !$0.name.isEmpty }.sorted { $0.name.count > $1.name.count }
        var found: [Match] = []
        var index = text.startIndex
        while let at = text[index...].firstIndex(of: "@") {
            index = text.index(after: at)
            // "name@example.com" isn't a mention.
            if at > text.startIndex, isNameCharacter(text[text.index(before: at)]) { continue }
            for candidate in candidates {
                guard let end = text.index(index, offsetBy: candidate.name.count, limitedBy: text.endIndex),
                      text[index..<end].compare(candidate.name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame,
                      end == text.endIndex || !isNameCharacter(text[end]) else { continue }
                found.append(Match(range: at..<end, id: candidate.id))
                index = end
                break
            }
        }
        return found
    }

    /// The agents mentioned, in order of first mention.
    public static func mentioned(in text: String, among agents: [(id: UUID, name: String)]) -> [UUID] {
        var seen = Set<UUID>()
        return matches(in: text, among: agents).map(\.id).filter { seen.insert($0).inserted }
    }

    /// The name being typed after an "@" at the end of `draft`, if any:
    /// the "@" starts a word and no newline follows it.
    public static func partial(in draft: String) -> (range: Range<String.Index>, query: String)? {
        guard let at = draft.lastIndex(of: "@") else { return nil }
        if at > draft.startIndex, isNameCharacter(draft[draft.index(before: at)]) { return nil }
        let query = draft[draft.index(after: at)...]
        guard !query.contains(where: \.isNewline), query.count <= 64 else { return nil }
        return (at..<draft.endIndex, String(query))
    }

    /// `draft` with the "@" being typed completed to `name`, then a space.
    public static func completing(_ draft: String, with name: String) -> String {
        guard let partial = partial(in: draft) else { return draft }
        return draft.replacingCharacters(in: partial.range, with: "@" + name + " ")
    }

    /// Names that complete `query`, shortest first.
    public static func completions(for query: String, among names: [String]) -> [String] {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .anchored]
        return names.filter { query.isEmpty || $0.range(of: query, options: options) != nil }
            .sorted { $0.count != $1.count ? $0.count < $1.count : $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func isNameCharacter(_ character: Character) -> Bool {
        character.isLetter || character.isNumber || character == "_"
    }
}

/// What a thread reads at the start of a turn: the chat's messages since its
/// last turn as `Name: text`, then why it is up.
public enum AgentTurnPrompt {
    /// Why a thread is taking a turn.
    public struct Reason: Equatable, Sendable {
        /// The user wrote; `true` when the message named this agent (or it
        /// is the only one in the chat), `false` when it went to everyone.
        public var human: Bool?
        /// Who @mentioned it, in order.
        public var mentionedBy: [String] = []
        public var interrupted = false
        /// Why the turn continues (the app was suspended mid-reply, …).
        public var note: String?

        public init(human: Bool? = nil, mentionedBy: [String] = [], interrupted: Bool = false, note: String? = nil) {
            self.human = human
            self.mentionedBy = mentionedBy
            self.interrupted = interrupted
            self.note = note
        }
    }

    public struct Message: Equatable, Sendable {
        public var name: String
        public var text: String
        public init(name: String, text: String) {
            self.name = name
            self.text = text
        }
    }

    /// The latest messages a thread catches up on; older ones are summarized as omitted.
    public static let catchUpLimit = 30
    public static let catchUpCharacters = 24_000

    public static func body(_ messages: [Message], reason: Reason) -> String {
        var kept: [Message] = []
        var characters = 0
        for message in messages.reversed() {
            characters += message.name.count + message.text.count + 2
            guard kept.count < catchUpLimit, kept.isEmpty || characters <= catchUpCharacters else { break }
            kept.insert(message, at: 0)
        }
        var lines: [String] = []
        let omitted = messages.count - kept.count
        if omitted > 0 {
            lines.append("(\(omitted) earlier message\(omitted == 1 ? "" : "s") in this chat \(omitted == 1 ? "is" : "are") omitted. Ask the user if you need them.)")
            lines.append("")
        }
        lines += kept.map { "\($0.name): \($0.text)" }
        let why = line(for: reason)
        if !why.isEmpty {
            if !lines.isEmpty { lines.append("") }
            lines.append(why)
        }
        return lines.joined(separator: "\n")
    }

    /// "The user interrupted your previous reply. The user wrote to you. @Scout mentioned you."
    public static func line(for reason: Reason) -> String {
        var parts: [String] = []
        if reason.interrupted { parts.append("The user interrupted your previous reply.") }
        switch reason.human {
        case true?: parts.append("The user wrote to you.")
        case false?: parts.append("The user wrote to everyone in the chat.")
        case nil: break
        }
        if !reason.mentionedBy.isEmpty {
            let names = reason.mentionedBy.map { "@" + $0 }
            let list = names.count == 1 ? names[0] : names.dropLast().joined(separator: ", ") + " and " + names.last!
            parts.append("\(list) mentioned you.")
        }
        if let note = reason.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " ")
    }

    /// The note for a turn that continues one iOS suspended.
    public static let continueNote = "Your previous reply was cut off when the app was suspended (the user's phone locked or they switched apps). Continue where you left off; don't repeat what you already said or redo finished steps."
}

/// The chat's message log (docs/multi-agent.md): every complete message
/// has a number; cursors count how many a thread has read.
public enum ChatLog {
    /// Numbers a chat saved before the log: each user message, and each run
    /// of replies from one author, is one message. `items` are (kind, author).
    public static func numbers(for items: [(kind: String, author: UUID?)]) -> [Int?] {
        var result = [Int?](repeating: nil, count: items.count)
        var seq = -1
        var previous: (kind: String, author: UUID?)?
        for (index, item) in items.enumerated() where item.kind == "user" || item.kind == "assistant" {
            if item.kind == "user" || previous?.kind != "assistant" || previous?.author != item.author { seq += 1 }
            result[index] = seq
            previous = item
        }
        return result
    }

    /// "Cartographer and Chronicler", "A, B and C".
    public static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        case 2: "\(names[0]) and \(names[1])"
        default: names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }
}
