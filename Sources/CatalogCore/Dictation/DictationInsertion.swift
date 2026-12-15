import Foundation

/// Where dictated text goes in a text the user may also be typing in: the
/// text before the cursor (or selection, which dictation replaces) and the
/// text after it. `compose` puts the dictation between them with the
/// spacing and capitalization a person would type. Offsets count
/// `Character`s.
public struct DictationInsertion: Equatable, Sendable {
    public let prefix: String
    public let suffix: String

    /// `selection` nil means the end of the text.
    public init(text: String, selection: Range<Int>? = nil) {
        let count = text.count
        let lower = min(max(selection?.lowerBound ?? count, 0), count)
        let upper = min(max(selection?.upperBound ?? count, lower), count)
        prefix = String(text.prefix(lower))
        suffix = String(text.dropFirst(upper))
    }

    public struct Composition: Equatable, Sendable {
        public var text: String
        /// The dictated text's place in `text` (the cursor goes to its end).
        public var dictated: Range<Int>
    }

    public func compose(_ dictation: String) -> Composition {
        var piece = dictation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !piece.isEmpty else {
            return Composition(text: prefix + suffix, dictated: prefix.count..<prefix.count)
        }
        if startsSentence, let first = piece.first, first.isLowercase {
            piece = first.uppercased() + piece.dropFirst()
        }
        var head = prefix
        if let last = prefix.last, !last.isWhitespace, !(piece.first.map(Self.isClosingPunctuation) ?? false) {
            head += " "
        }
        var tail = suffix
        if let next = suffix.first, !next.isWhitespace, !Self.isClosingPunctuation(next) {
            tail = " " + tail
        }
        let start = head.count
        return Composition(text: head + piece + tail, dictated: start..<(start + piece.count))
    }

    /// Whether dictation here begins a sentence (start of the text, after
    /// a blank line or after a full stop), so its first letter is capitalized.
    var startsSentence: Bool {
        let trimmed = prefix.trimmingCharacters(in: .whitespaces)
        guard let last = trimmed.last else { return true }
        if last.isNewline { return true }
        return ".!?".contains(last)
    }

    static func isClosingPunctuation(_ c: Character) -> Bool { ",.;:!?)]}…'’\"".contains(c) }
}
