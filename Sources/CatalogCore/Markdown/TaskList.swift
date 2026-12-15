import Foundation

// Adapted from Sources/Catalog/TaskList.swift: the syntax half only (the Mac
// file's drawing and NSTextView parts stay there). Keep the pattern in sync.

/// Markdown task list items (`- [ ] to do`, `1. [x] done`).
public enum TaskList {

    /// One task item's syntax on a line, in line-local UTF-16 coordinates.
    public struct Item: Equatable, Sendable {
        /// Leading indentation, shown as is.
        public let indent: NSRange
        /// The list marker: `-`, `*`, `+`, `1.` or `1)`.
        public let marker: NSRange
        /// The character between the brackets: ` `, `x` or `X`.
        public let state: NSRange
        public let checked: Bool
        /// Marker through the space after `]`: the concealed syntax.
        public let syntax: NSRange
        /// Where the item's text begins.
        public var contentStart: Int { NSMaxRange(syntax) }
    }

    /// Any marker, at any indent, then `[ ]`, `[x]` or `[X]` and a space.
    static let pattern = try! NSRegularExpression(pattern: #"^([ \t]*)([-*+]|\d{1,9}[.)]) \[([ xX])\] "#)

    public static func item(in line: String) -> Item? {
        let ns = line as NSString
        guard let m = pattern.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        let state = m.range(at: 3)
        let marker = m.range(at: 2)
        return Item(indent: m.range(at: 1), marker: marker, state: state,
                    checked: ns.substring(with: state) != " ",
                    syntax: NSRange(location: marker.location, length: NSMaxRange(m.range) - marker.location))
    }

    /// The source with the task on 0-based line `line` checked or unchecked
    /// (`[ ]` ↔ `[x]`), or nil when that line isn't a task item. Line breaks
    /// (LF or CRLF) and everything else stay byte for byte.
    public static func toggled(_ text: String, line: Int, checked: Bool) -> String? {
        var lines = text.components(separatedBy: "\n")
        guard lines.indices.contains(line) else { return nil }
        let original = lines[line]
        let hasCR = original.hasSuffix("\r")
        let body = hasCR ? String(original.dropLast()) : original
        guard let item = item(in: body) else { return nil }
        let replaced = (body as NSString).replacingCharacters(in: item.state, with: checked ? "x" : " ")
        lines[line] = replaced + (hasCR ? "\r" : "")
        return lines.joined(separator: "\n")
    }
}
