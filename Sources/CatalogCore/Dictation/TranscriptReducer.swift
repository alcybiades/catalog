import Foundation

/// One result from a speech engine, in the order the engine sends them.
/// Engines report a phrase as it is heard (`volatile`, replaced by the next
/// volatile result) and then once more when it is settled (`final`). Times
/// are seconds into the audio; they let a final result retire only the
/// volatile text it covers.
public enum TranscriptUpdate: Equatable, Sendable {
    case volatile(String, start: Double = 0)
    case final(String, start: Double = 0, end: Double = .infinity)
}

/// Folds an engine's results into the transcript so far: the finalized
/// text (which never changes once written) plus the volatile tail that is
/// still being revised. Pure; the dictation controller owns one per
/// recording and no length cap applies.
public struct TranscriptReducer: Equatable, Sendable {
    public private(set) var finalized = ""
    public private(set) var volatile = ""
    private var volatileStart: Double = 0

    public init() {}

    /// Finalized and volatile text joined, as the user would read it.
    public var text: String { Self.join(finalized, volatile) }

    public var isEmpty: Bool { finalized.isEmpty && volatile.isEmpty }

    /// Applies a result. Returns the text newly finalized by it (empty for a
    /// volatile result), which the caller commits to the draft.
    @discardableResult
    public mutating func apply(_ update: TranscriptUpdate) -> String {
        switch update {
        case .volatile(let text, let start):
            volatile = Self.normalize(text)
            volatileStart = start
            return ""
        case .final(let text, _, let end):
            let phrase = Self.normalize(text)
            // The final covers the volatile phrase it settles; a volatile
            // result for later audio (sent ahead of this final) stays.
            if volatileStart < end { volatile = "" }
            guard !phrase.isEmpty else { return "" }
            let before = finalized
            finalized = Self.join(finalized, phrase)
            return String(finalized.dropFirst(before.count))
        }
    }

    /// The engine stopped without settling its last phrase: keep what was
    /// heard. Returns the text newly finalized.
    @discardableResult
    public mutating func commitVolatile() -> String {
        let tail = volatile
        volatile = ""
        guard !tail.isEmpty else { return "" }
        let before = finalized
        finalized = Self.join(finalized, tail)
        return String(finalized.dropFirst(before.count))
    }

    public mutating func discardVolatile() { volatile = "" }

    /// Collapses runs of whitespace (engines start later phrases with a space).
    static func normalize(_ text: String) -> String {
        text.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Joins two pieces of transcript with one space, none before closing punctuation.
    public static func join(_ head: String, _ tail: String) -> String {
        guard !head.isEmpty else { return tail }
        guard !tail.isEmpty else { return head }
        if let first = tail.first, ",.;:!?)]}…".contains(first) { return head + tail }
        if head.last?.isWhitespace == true { return head + tail }
        return head + " " + tail
    }
}
