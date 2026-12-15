import Foundation

/// A note split into the blocks a reader view draws: headings, paragraphs,
/// list and task items, quotes, code, tables, rules and images. Inline
/// Markdown (bold, links, code spans) stays in each block's text for the
/// view to style. Tables come from the shared table engine
/// (`MarkdownTables`, mirrored from the Mac), so what the reader shows as a
/// table is exactly what the agent's table tools address.
///
/// New in CatalogCore (the Mac renders through its NSTextView highlighter).
public enum MarkdownBlocks {

    public struct Block: Identifiable, Equatable, Sendable {
        /// Its position in the document.
        public var id: Int
        public var kind: Kind
        /// The 0-based source line it starts on.
        public var line: Int
    }

    public enum Alignment: String, Equatable, Sendable { case none, left, center, right }

    public enum Kind: Equatable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String)
        /// `depth` counts nesting (0 at the margin); `marker` is "•" or "3.";
        /// `task` is nil for a plain item, else whether it's checked.
        case listItem(depth: Int, marker: String, task: Bool?, text: String)
        case quote(String)
        case code(language: String?, text: String)
        case table(Table)
        case rule
        case image(alt: String, source: String)
    }

    public struct Table: Equatable, Sendable {
        public var headers: [String]
        public var alignments: [Alignment]
        /// Body rows, each with one cell per column (Markdown, `\|` unescaped).
        public var rows: [[String]]
        public var name: String?

        public init(headers: [String], alignments: [Alignment], rows: [[String]], name: String?) {
            self.headers = headers
            self.alignments = alignments
            self.rows = rows
            self.name = name
        }
    }

    private static let heading = try! NSRegularExpression(pattern: #"^[ \t]{0,3}(#{1,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$"#)
    private static let rule = try! NSRegularExpression(pattern: #"^[ \t]{0,3}([-*_])([ \t]*\1){2,}[ \t]*$"#)
    private static let listItem = try! NSRegularExpression(pattern: #"^([ \t]*)([-*+]|\d{1,9}[.)])[ \t]+(.*)$"#)
    private static let fence = try! NSRegularExpression(pattern: #"^[ \t]{0,3}(`{3,}|~{3,})[ \t]*([^`\s]*)"#)
    private static let image = try! NSRegularExpression(pattern: #"^[ \t]*!\[([^\]]*)\]\(([^)\s]+)(?:[ \t]+"[^"]*")?\)[ \t]*$"#)
    private static let comment = try! NSRegularExpression(pattern: #"^[ \t]*<!--.*-->[ \t]*$"#)

    private static func match(_ regex: NSRegularExpression, _ line: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length))
    }

    private static func group(_ m: NSTextCheckingResult, _ i: Int, _ line: String) -> String? {
        let range = m.range(at: i)
        guard range.location != NSNotFound else { return nil }
        return (line as NSString).substring(with: range)
    }

    public static func parse(_ text: String) -> [Block] {
        let lines = text.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        var tablesByLine: [Int: MarkdownTables.Table] = [:]
        for table in MarkdownTables.parse(text) { tablesByLine[table.startLine] = table }

        var blocks: [Block] = []
        func add(_ kind: Kind, _ line: Int) { blocks.append(Block(id: blocks.count, kind: kind, line: line)) }

        var paragraph: [String] = []
        var paragraphLine = 0
        func flush() {
            guard !paragraph.isEmpty else { return }
            add(.paragraph(paragraph.joined(separator: "\n")), paragraphLine)
            paragraph = []
        }

        var i = 0
        // Front matter.
        if lines.first == "---", let end = lines.dropFirst().firstIndex(where: { $0 == "---" || $0 == "..." }) { i = end + 1 }

        while i < lines.count {
            let line = lines[i]
            if let table = tablesByLine[i] {
                flush()
                let columns = table.columnCount
                let rows = (2..<table.rows.count).map { row in (0..<columns).map { table.value(row: row, column: $0) } }
                add(.table(Table(headers: table.headers, alignments: table.alignments.map { Alignment(rawValue: $0.rawValue) ?? .none },
                                 rows: rows, name: table.name)), i)
                i = table.endLine
                continue
            }
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { flush(); i += 1; continue }
            if match(comment, line) != nil { flush(); i += 1; continue }

            if let m = match(fence, line) {
                flush()
                let marker = group(m, 1, line) ?? "```"
                let language = group(m, 2, line).flatMap { $0.isEmpty ? nil : $0 }
                var body: [String] = []
                var j = i + 1
                while j < lines.count, !lines[j].trimmingCharacters(in: .whitespaces).hasPrefix(String(marker.prefix(3))) {
                    body.append(lines[j]); j += 1
                }
                add(.code(language: language, text: body.joined(separator: "\n")), i)
                i = min(j + 1, lines.count)
                continue
            }
            if let m = match(heading, line) {
                flush()
                add(.heading(level: group(m, 1, line)?.count ?? 1, text: group(m, 2, line) ?? ""), i)
                i += 1; continue
            }
            // Setext: a one-line paragraph underlined with === or ---.
            if paragraph.count == 1, !trimmed.isEmpty, trimmed.allSatisfy({ $0 == "=" }) || (trimmed.count >= 2 && trimmed.allSatisfy({ $0 == "-" })) {
                let title = paragraph[0]
                paragraph = []
                add(.heading(level: trimmed.first == "=" ? 1 : 2, text: title), paragraphLine)
                i += 1; continue
            }
            if match(rule, line) != nil { flush(); add(.rule, i); i += 1; continue }
            if trimmed.hasPrefix(">") {
                flush()
                var quoted: [String] = []
                let start = i
                while i < lines.count, lines[i].trimmingCharacters(in: .whitespaces).hasPrefix(">") {
                    var rest = Substring(lines[i].trimmingCharacters(in: .whitespaces).dropFirst())
                    if rest.first == " " { rest = rest.dropFirst() }
                    quoted.append(String(rest)); i += 1
                }
                add(.quote(quoted.joined(separator: "\n")), start)
                continue
            }
            if let m = match(listItem, line) {
                flush()
                let indent = (group(m, 1, line) ?? "").reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
                let rawMarker = group(m, 2, line) ?? "-"
                let marker = rawMarker.first.map { "-*+".contains($0) } == true ? "•" : rawMarker
                var task: Bool?
                var text = group(m, 3, line) ?? ""
                if let item = TaskList.item(in: line) {
                    task = item.checked
                    text = (line as NSString).substring(from: item.contentStart)
                }
                let start = i
                i += 1
                // Lazy continuation lines: indented text that isn't a new block.
                while i < lines.count, let next = Optional(lines[i]), !next.trimmingCharacters(in: .whitespaces).isEmpty,
                      next.hasPrefix(" ") || next.hasPrefix("\t"), match(listItem, next) == nil, tablesByLine[i] == nil,
                      match(fence, next) == nil {
                    text += " " + next.trimmingCharacters(in: .whitespaces); i += 1
                }
                add(.listItem(depth: indent / 2, marker: marker, task: task, text: text), start)
                continue
            }
            if let m = match(image, line) {
                flush()
                add(.image(alt: group(m, 1, line) ?? "", source: group(m, 2, line) ?? ""), i)
                i += 1; continue
            }
            if paragraph.isEmpty { paragraphLine = i }
            paragraph.append(trimmed)
            i += 1
        }
        flush()
        return blocks
    }
}
