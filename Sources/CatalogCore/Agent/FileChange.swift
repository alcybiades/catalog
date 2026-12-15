import Foundation

/// What one agent tool call changed in the folder: enough to show an
/// "Edited X" chip with a diff, and to undo that one change while the file
/// is still as the agent left it. (On the Mac, an agent's edit to an open
/// note is one step on the note's undo stack; the phone has no open
/// buffers, so the chat keeps the before/after text instead.)
public struct FileChange: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case created, edited, moved }
    public var kind: Kind
    /// The file, relative to the folder (after a move: where it is now).
    public var path: String
    /// Moves: where it was.
    public var from: String?
    /// Edits: the text before. nil for created files and moves.
    public var before: String?
    /// The text the agent left (nil for moves, or when too large to keep).
    public var after: String?
    /// The change was undone.
    public var undone: Bool?

    /// Larger files are changed but not kept for undo.
    public static let maxStored = 200_000

    public init(kind: Kind, path: String, from: String? = nil, before: String? = nil, after: String? = nil) {
        self.kind = kind
        self.path = path
        self.from = from
        self.before = before
        self.after = after
    }

    /// Taken before the tool runs.
    public struct Baseline: Sendable {
        var kind: Kind
        var path: String
        var before: String?
        var from: String?

        public init(kind: Kind, path: String, before: String?, from: String? = nil) {
            self.kind = kind
            self.path = path
            self.before = before
            self.from = from
        }

        /// The change, once the tool has run.
        public func finished(scope: FileScope) -> FileChange? {
            if kind == .moved { return FileChange(kind: .moved, path: path, from: from) }
            guard let url = try? scope.resolve(path, allowRoot: false), let data = try? CoordinatedFiles.read(url),
                  data.count <= FileChange.maxStored, let after = String(data: data, encoding: .utf8) else { return nil }
            if kind == .edited, before == after { return nil }
            return FileChange(kind: kind, path: path, before: before, after: after)
        }
    }

    /// The chip's words: "Created notes/a.md", "Edited a.md · +3 −1".
    public var summary: String {
        switch kind {
        case .created: return "Created \(path)"
        case .moved: return "Moved \(from ?? "") → \(path)"
        case .edited:
            let lines = diff()
            let added = lines.filter { $0.kind == .added }.count, removed = lines.filter { $0.kind == .removed }.count
            return "Edited \(path) · +\(added) −\(removed)"
        }
    }

    // MARK: Diff

    public struct DiffLine: Equatable, Sendable, Identifiable {
        public enum Kind: String, Sendable { case same, added, removed, gap }
        public var kind: Kind
        public var text: String
        public var id: Int
    }

    /// A line diff of the change, with unchanged runs longer than
    /// `context * 2` collapsed into a gap line.
    public func diff(context: Int = 2) -> [DiffLine] {
        func lines(_ text: String?) -> [String] {
            var lines = (text ?? "").components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }   // the final newline isn't a line
            return lines
        }
        let old = lines(before), new = lines(after)
        let raw: [(DiffLine.Kind, String)]
        switch kind {
        case .moved: return []
        case .created: raw = new.map { (.added, $0) }
        case .edited: raw = Self.lineDiff(old, new)
        }
        // Collapse long unchanged runs.
        var out: [(DiffLine.Kind, String)] = []
        var index = 0
        while index < raw.count {
            guard raw[index].0 == .same else { out.append(raw[index]); index += 1; continue }
            var end = index
            while end < raw.count, raw[end].0 == .same { end += 1 }
            let run = Array(raw[index..<end])
            let leading = index == 0 ? 0 : context, trailing = end == raw.count ? 0 : context
            if run.count > leading + trailing + 1 {
                out += run.prefix(leading)
                out.append((.gap, "\(run.count - leading - trailing) unchanged lines"))
                out += run.suffix(trailing)
            } else {
                out += run
            }
            index = end
        }
        return out.enumerated().map { DiffLine(kind: $0.element.0, text: $0.element.1, id: $0.offset) }
    }

    /// Common prefix and suffix trimmed, then an LCS over what's left
    /// (or all removed then all added when that would be too large).
    static func lineDiff(_ old: [String], _ new: [String]) -> [(DiffLine.Kind, String)] {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let a = Array(old[prefix..<(old.count - suffix)]), b = Array(new[prefix..<(new.count - suffix)])
        var middle: [(DiffLine.Kind, String)] = []
        if a.count * b.count > 4_000_000 {
            middle = a.map { (.removed, $0) } + b.map { (.added, $0) }
        } else {
            var table = [[Int]](repeating: [Int](repeating: 0, count: b.count + 1), count: a.count + 1)
            for i in stride(from: a.count - 1, through: 0, by: -1) {
                for j in stride(from: b.count - 1, through: 0, by: -1) {
                    table[i][j] = a[i] == b[j] ? table[i + 1][j + 1] + 1 : max(table[i + 1][j], table[i][j + 1])
                }
            }
            var i = 0, j = 0
            while i < a.count || j < b.count {
                if i < a.count, j < b.count, a[i] == b[j] { middle.append((.same, a[i])); i += 1; j += 1 }
                else if j < b.count, i == a.count || table[i][j + 1] >= table[i + 1][j] { middle.append((.added, b[j])); j += 1 }
                else { middle.append((.removed, a[i])); i += 1 }
            }
        }
        return old.prefix(prefix).map { (.same, $0) } + middle + old.suffix(suffix).map { (.same, $0) }
    }

    // MARK: Undo

    /// Why the change can't be undone now, or nil when it can.
    public func undoProblem(in scope: FileScope) -> String? {
        if undone == true { return "Already undone." }
        switch kind {
        case .moved:
            guard let from, let source = try? scope.resolve(path, allowRoot: false), let back = try? scope.resolve(from, allowRoot: false)
            else { return "The file is outside the folder." }
            if !CoordinatedFiles.exists(source) { return "\(path) is gone." }
            if CoordinatedFiles.exists(back) { return "Something else is at \(from) now." }
            return nil
        case .created, .edited:
            guard let after, let url = try? scope.resolve(path, allowRoot: false) else { return "This change is too large to undo here." }
            guard let data = try? CoordinatedFiles.read(url) else { return "\(path) is gone." }
            return String(data: data, encoding: .utf8) == after ? nil : "\(path) has changed since; undo it in the file instead."
        }
    }

    /// Puts things back as they were, refusing if the file has changed since.
    public func undo(in scope: FileScope) throws {
        if let problem = undoProblem(in: scope) { throw CoordinatedFiles.Failure(problem) }
        let url = try scope.resolve(path, allowRoot: false)
        switch kind {
        case .moved:
            try CoordinatedFiles.move(url, to: try scope.resolve(from ?? "", allowRoot: false))
        case .created:
            try CoordinatedFiles.delete(url)
        case .edited:
            try CoordinatedFiles.write(Data((before ?? "").utf8), to: url, expected: Data((after ?? "").utf8))
        }
    }
}
