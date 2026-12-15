import Foundation

/// The assistant's table engine: every GitHub-flavored pipe table in a note
/// as a model it can address and change, written back as minimal text edits.
///
/// Pure (Foundation only) so it runs anywhere and is tested on its own; the
/// tools (`NoteTableTools`) put it on the open tab's buffer or the file.
///
/// What counts as a table matches the editor (`MarkdownTable`): a header
/// row and a delimiter row with as many cells, then body rows up to a blank
/// line or another block; leading and trailing pipes optional, `\|` a pipe
/// inside a cell (also inside inline code, as in GFM: an unescaped pipe
/// always splits). Tables may sit in blockquotes (each row keeps its `>`
/// markers) or be indented under list items (fewer than four columns, as the
/// editor renders them). Front matter and fenced code are skipped.
///
/// Writing keeps everything it doesn't change byte for byte: other tables,
/// prose, line endings (LF or CRLF; new lines use the table's), untouched
/// rows, and untouched cells within a changed row. Padding policy: a table
/// whose pipes line up in every row ("aligned", by display width, CJK and
/// emoji counting two columns) is re-padded as a whole after a change so it
/// stays aligned; any other table stays as it is and new or changed cells are
/// written compactly (`| value |`, or `|value|` when its header has no
/// padding). New tables are written aligned.
///
/// Cell values are Markdown text: pipes are escaped (`\|`) and line breaks
/// become `<br>`. Reading gives a cell's Markdown with `\|` unescaped.
enum MarkdownTables {

    struct Failure: Error, Equatable, CustomStringConvertible {
        var message: String
        init(_ message: String) { self.message = message }
        var description: String { message }
    }

    enum Alignment: String, Equatable { case none, left, center, right }

    // MARK: - Lines

    /// One line of the note, and the line break after it ("" at the end).
    struct Line: Equatable {
        var text: String
        var eol: String
    }

    static func lines(of text: String) -> [Line] {
        var result: [Line] = []
        let units = Array(text.utf16)
        var start = 0
        var index = 0
        while index < units.count {
            let unit = units[index]
            if unit == 0x0A || unit == 0x0D {
                var end = index + 1
                if unit == 0x0D, end < units.count, units[end] == 0x0A { end += 1 }
                result.append(Line(text: String(decoding: units[start..<index], as: UTF16.self),
                                   eol: String(decoding: units[index..<end], as: UTF16.self)))
                start = end
                index = end
            } else {
                index += 1
            }
        }
        if start < units.count { result.append(Line(text: String(decoding: units[start...], as: UTF16.self), eol: "")) }
        return result
    }

    static func join(_ lines: [Line]) -> String {
        var out = ""
        for line in lines { out += line.text; out += line.eol }
        return out
    }

    /// The note's most common line break, LF when it has none.
    static func dominantEOL(_ lines: [Line]) -> String {
        var crlf = 0, lf = 0, cr = 0
        for line in lines {
            switch line.eol {
            case "\r\n": crlf += 1
            case "\n": lf += 1
            case "\r": cr += 1
            default: break
            }
        }
        if crlf > lf && crlf >= cr { return "\r\n" }
        if cr > lf && cr > crlf { return "\r" }
        return "\n"
    }

    // MARK: - Rows

    /// One row's source, split so that untouched parts render back exactly:
    /// `prefix` (quote markers and indentation), optional pipes, the raw
    /// text between pipes (padding included), and trailing whitespace.
    struct Row: Equatable {
        var prefix: String
        var leadingPipe: Bool
        var segments: [String]
        var trailingPipe: Bool
        var suffix: String

        var rendered: String {
            prefix + (leadingPipe ? "|" : "") + segments.joined(separator: "|") + (trailingPipe ? "|" : "") + suffix
        }

        /// A cell's source without padding (still escaped).
        func source(_ column: Int) -> String {
            column < segments.count ? segments[column].trimmingCharacters(in: .whitespaces) : ""
        }
    }

    /// Quote markers at the start of a line: how many, and how many UTF-16
    /// units they and their spaces take.
    static func quoteMarkers(_ line: String) -> (depth: Int, length: Int) {
        let scalars = Array(line.unicodeScalars)
        var index = 0
        var depth = 0
        var length = 0
        while true {
            var probe = index
            while probe < scalars.count, scalars[probe] == " " || scalars[probe] == "\t" { probe += 1 }
            guard probe < scalars.count, scalars[probe] == ">" else { break }
            probe += 1
            if probe < scalars.count, scalars[probe] == " " || scalars[probe] == "\t" { probe += 1 }
            depth += 1
            index = probe
            length = index
        }
        return (depth, length)
    }

    /// Splits a line into a row, after `depth` quote markers. Nil for a blank line.
    static func parseRow(_ line: String, depth: Int) -> Row? {
        let scalars = Array(line.unicodeScalars)
        var index = 0
        var markers = 0
        while markers < depth {
            while index < scalars.count, scalars[index] == " " || scalars[index] == "\t" { index += 1 }
            guard index < scalars.count, scalars[index] == ">" else { return nil }
            index += 1
            if index < scalars.count, scalars[index] == " " || scalars[index] == "\t" { index += 1 }
            markers += 1
        }
        while index < scalars.count, scalars[index] == " " || scalars[index] == "\t" { index += 1 }
        var end = scalars.count
        while end > index, scalars[end - 1] == " " || scalars[end - 1] == "\t" { end -= 1 }
        guard index < end else { return nil }
        func text(_ range: Range<Int>) -> String {
            var view = String.UnicodeScalarView()
            view.append(contentsOf: scalars[range])
            return String(view)
        }
        var pipes: [Int] = []
        var probe = index
        while probe < end {
            if scalars[probe] == "\\" { probe += 2; continue }
            if scalars[probe] == "|" { pipes.append(probe) }
            probe += 1
        }
        let leading = pipes.first == index
        let trailing = pipes.last == end - 1 && (pipes.count > 1 || !leading)
        let contentStart = leading ? index + 1 : index
        let contentEnd = trailing ? end - 1 : end
        var segments: [String] = []
        var segmentStart = contentStart
        for pipe in pipes where pipe >= contentStart && pipe < contentEnd {
            segments.append(text(segmentStart..<pipe))
            segmentStart = pipe + 1
        }
        segments.append(text(segmentStart..<max(segmentStart, contentEnd)))
        return Row(prefix: text(0..<index), leadingPipe: leading, segments: segments, trailingPipe: trailing,
                   suffix: text(end..<scalars.count))
    }

    static func hasPipe(_ row: Row) -> Bool { row.leadingPipe || row.trailingPipe || row.segments.count > 1 }

    static func alignments(ofDelimiter row: Row) -> [Alignment]? {
        guard hasPipe(row) else { return nil }
        var result: [Alignment] = []
        for segment in row.segments {
            let text = segment.trimmingCharacters(in: .whitespaces)
            guard text.range(of: #"^:?-+:?$"#, options: .regularExpression) != nil else { return nil }
            let left = text.hasPrefix(":"), right = text.hasSuffix(":") && text.count > 1
            result.append(left && right ? .center : right ? .right : left ? .left : .none)
        }
        return result
    }

    // MARK: - Tables

    struct Table: Equatable {
        /// 1-based, in file order.
        var index: Int
        /// The header row's line (0-based).
        var startLine: Int
        /// Header, delimiter, then body rows.
        var rows: [Row]
        /// The line break after each row.
        var eols: [String]
        var alignments: [Alignment]
        var quoteDepth: Int
        /// From `<!-- table: name -->` just above the table.
        var name: String?
        var nameLine: Int?
        /// The headings the table sits under, outermost first.
        var headingPath: [String]
        /// Which table it is among those under the same headings (1-based), and how many there are.
        var sectionOrdinal = 1
        var sectionCount = 1

        var columnCount: Int { alignments.count }
        var bodyCount: Int { rows.count - 2 }
        var endLine: Int { startLine + rows.count }

        /// A cell's Markdown, `\|` unescaped. `row` 0 is the header, 2… the body.
        func value(row: Int, column: Int) -> String { MarkdownTables.unescape(rows[row].source(column)) }

        var headers: [String] { (0..<columnCount).map { value(row: 0, column: $0) } }

        /// The short handle an agent can use: its name, else its heading
        /// path (with "#n" when the section has several tables), else "#index".
        var ref: String {
            if let name { return name }
            if !headingPath.isEmpty { return headingPath.joined(separator: " > ") + (sectionCount > 1 ? " #\(sectionOrdinal)" : "") }
            return "#\(index)"
        }

        /// The key column (0-based): the first header that reads Name, ID,
        /// Title or Key (ignoring case and Markdown), else the first column.
        var keyColumn: Int {
            let keys: Set<String> = ["name", "id", "title", "key"]
            return headers.firstIndex { keys.contains(MarkdownTables.normalize($0)) } ?? 0
        }

        var text: String { rows.map(\.rendered).joined(separator: "\n") }
        var version: String { MarkdownTables.fingerprint(text) }
    }

    /// Where a table can't start or must end: a heading, quote, fence, list
    /// item, thematic break or HTML comment (as `MarkdownTable` reads them).
    private static let blockStart = try! NSRegularExpression(
        pattern: #"^[ \t]{0,3}(#{1,6}([ \t]|$)|>|```|~~~|[-*+][ \t]|\d+[.)][ \t]|<!--)|^[ \t]*([-*_])([ \t]*\3){2,}[ \t]*$"#)
    private static let fenceOpen = try! NSRegularExpression(pattern: #"^[ \t]{0,3}(`{3,}|~{3,})"#)
    private static let atxHeading = try! NSRegularExpression(pattern: #"^[ \t]{0,3}(#{1,6})(?:[ \t]+(.*?))?(?:[ \t]+#+)?[ \t]*$"#)
    private static let setextUnderline = try! NSRegularExpression(pattern: #"^[ \t]{0,3}(=+|-{2,})[ \t]*$"#)
    private static let nameComment = try! NSRegularExpression(pattern: #"^[ \t]*<!--[ \t]*table:[ \t]*(.*?)[ \t]*-->[ \t]*$"#, options: [.caseInsensitive])

    private static func matches(_ regex: NSRegularExpression, _ text: String) -> NSTextCheckingResult? {
        regex.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }

    /// The line's content after `depth` quote markers, or nil when it has fewer.
    private static func content(_ line: String, depth: Int) -> String? {
        let markers = quoteMarkers(line)
        guard markers.depth >= depth else { return nil }
        if depth == 0 { return line }
        // Strip exactly `depth` markers.
        var rest = Substring(line)
        for _ in 0..<depth {
            rest = rest.drop { $0 == " " || $0 == "\t" }
            guard rest.first == ">" else { return nil }
            rest = rest.dropFirst()
            if rest.first == " " || rest.first == "\t" { rest = rest.dropFirst() }
        }
        return String(rest)
    }

    private static func isBlank(_ text: String) -> Bool { text.allSatisfy { $0 == " " || $0 == "\t" } }

    private static func isRowLike(_ line: String, depth: Int) -> Bool {
        guard quoteMarkers(line).depth == depth, let body = content(line, depth: depth), !isBlank(body) else { return false }
        return matches(blockStart, body) == nil
    }

    /// Every table in the note, top to bottom.
    static func parse(_ lines: [Line]) -> [Table] {
        var tables: [Table] = []
        var headings: [(level: Int, text: String)] = []
        var index = 0
        // Front matter: a first line of `---` up to the next `---` or `...`.
        if let first = lines.first, first.text.trimmingCharacters(in: .whitespaces) == "---" {
            var probe = 1
            while probe < lines.count {
                let text = lines[probe].text.trimmingCharacters(in: .whitespaces)
                if text == "---" || text == "..." { index = probe + 1; break }
                probe += 1
            }
        }
        var fence: (character: Character, length: Int, depth: Int)?
        var previousParagraph: String?
        while index < lines.count {
            let line = lines[index].text
            let depth = quoteMarkers(line).depth
            let body = content(line, depth: depth) ?? line
            if let open = fence {
                // Inside fenced code: only its closing fence matters.
                if let inner = content(line, depth: open.depth) {
                    let trimmed = inner.trimmingCharacters(in: .whitespaces)
                    if trimmed.count >= open.length, trimmed.allSatisfy({ $0 == open.character }) { fence = nil }
                }
                index += 1
                continue
            }
            if let match = matches(fenceOpen, body) {
                let marker = (body as NSString).substring(with: match.range(at: 1))
                fence = (marker.first!, marker.count, depth)
                previousParagraph = nil
                index += 1
                continue
            }
            if depth == 0, let match = matches(atxHeading, body) {
                let level = match.range(at: 1).length
                let title = match.range(at: 2).location == NSNotFound ? "" : (body as NSString).substring(with: match.range(at: 2))
                headings.removeAll { $0.level >= level }
                headings.append((level, plainText(title)))
                previousParagraph = nil
                index += 1
                continue
            }
            if depth == 0, let paragraph = previousParagraph, let match = matches(setextUnderline, body) {
                let level = (body as NSString).substring(with: match.range(at: 1)).hasPrefix("=") ? 1 : 2
                headings.removeAll { $0.level >= level }
                headings.append((level, plainText(paragraph)))
                previousParagraph = nil
                index += 1
                continue
            }
            // A header row and a delimiter row start a table.
            if index + 1 < lines.count, isRowLike(line, depth: depth), isRowLike(lines[index + 1].text, depth: depth),
               let header = parseRow(line, depth: depth), let delimiter = parseRow(lines[index + 1].text, depth: depth),
               leadingIndent(header.prefix, afterQuotes: depth) < 4,
               let alignments = alignments(ofDelimiter: delimiter), alignments.count == header.segments.count {
                var rows = [header, delimiter]
                var eols = [lines[index].eol, lines[index + 1].eol]
                var next = index + 2
                while next < lines.count, isRowLike(lines[next].text, depth: depth), let row = parseRow(lines[next].text, depth: depth) {
                    rows.append(row)
                    eols.append(lines[next].eol)
                    next += 1
                }
                var name: String?
                var nameLine: Int?
                var above = index - 1
                if above >= 0, content(lines[above].text, depth: depth).map(isBlank) == true { above -= 1 }
                if above >= 0, let text = content(lines[above].text, depth: depth), let match = matches(nameComment, text) {
                    let found = (text as NSString).substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
                    if !found.isEmpty { name = found; nameLine = above }
                }
                tables.append(Table(index: tables.count + 1, startLine: index, rows: rows, eols: eols, alignments: alignments,
                                    quoteDepth: depth, name: name, nameLine: nameLine, headingPath: headings.map(\.text)))
                previousParagraph = nil
                index = next
                continue
            }
            previousParagraph = depth == 0 && !isBlank(body) && matches(blockStart, body) == nil ? body : nil
            index += 1
        }
        // Ordinals among tables under the same headings.
        var groups: [[String]: [Int]] = [:]
        for (position, table) in tables.enumerated() { groups[table.headingPath.map(normalize), default: []].append(position) }
        for positions in groups.values {
            for (ordinal, position) in positions.enumerated() {
                tables[position].sectionOrdinal = ordinal + 1
                tables[position].sectionCount = positions.count
            }
        }
        return tables
    }

    static func parse(_ text: String) -> [Table] { parse(lines(of: text)) }

    /// Columns of indentation before the first cell, after the quote markers.
    private static func leadingIndent(_ prefix: String, afterQuotes depth: Int) -> Int {
        let rest = content(prefix, depth: depth) ?? prefix
        return rest.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) }
    }

    // MARK: - Text

    /// `\|` → `|`.
    static func unescape(_ source: String) -> String { source.replacingOccurrences(of: "\\|", with: "|") }

    /// A value as cell source: trimmed, line breaks as `<br>`, pipes escaped.
    static func cellSource(_ value: String) -> String {
        var text = value.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: "<br>")
        var out = ""
        var escaped = false
        for character in text {
            if character == "|" && !escaped { out += "\\|" } else { out.append(character) }
            escaped = character == "\\" && !escaped
        }
        return out
    }

    /// A cell's text with Markdown removed: links and images become their
    /// text, emphasis, code and HTML tags go, `<br>` is a space.
    static func plainText(_ markdown: String) -> String {
        var text = unescape(markdown)
        let replacements: [(String, String)] = [
            (#"!\[([^\]]*)\]\([^)]*\)"#, "$1"),
            (#"\[([^\]]*)\]\([^)]*\)"#, "$1"),
            (#"\[([^\]]*)\]\[[^\]]*\]"#, "$1"),
            (#"(?i)<br\s*/?>"#, " "),
            (#"<[^>]+>"#, ""),
            (#"`+([^`]*)`+"#, "$1"),
            (#"(\*\*|__)(.+?)\1"#, "$2"),
            (#"(?<![\w*])\*(?!\s)(.+?)(?<!\s)\*(?![\w*])"#, "$1"),
            (#"(?<![\w_])_(?!\s)(.+?)(?<!\s)_(?![\w_])"#, "$1"),
            (#"~~(.+?)~~"#, "$1"),
            (#"\\([\\`*_{}\[\]()#+\-.!|~<>])"#, "$1"),
        ]
        for (pattern, template) in replacements {
            text = text.replacingOccurrences(of: pattern, with: template, options: .regularExpression)
        }
        return text.components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// For comparing headers and keys: plain text, lowercased, whitespace collapsed.
    static func normalize(_ markdown: String) -> String {
        plainText(markdown).lowercased()
    }

    /// A short hash of `text` (FNV-1a, 64-bit, as 12 hex digits).
    static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        return String(String(hash, radix: 16).leftPadded(to: 16).suffix(12))
    }

    /// Columns a string takes in a monospaced editor: East Asian wide and
    /// fullwidth characters and emoji take two.
    static func displayWidth(_ text: String) -> Int {
        var width = 0
        for character in text {
            guard let first = character.unicodeScalars.first else { continue }
            let value = first.value
            if first.properties.isEmojiPresentation || character.unicodeScalars.contains(where: { $0.value == 0xFE0F }) && first.properties.isEmoji {
                width += 2
            } else if (0x1100...0x115F).contains(value) || (0x2E80...0x303E).contains(value) || (0x3041...0x33FF).contains(value)
                        || (0x3400...0x4DBF).contains(value) || (0x4E00...0x9FFF).contains(value) || (0xA000...0xA4CF).contains(value)
                        || (0xAC00...0xD7A3).contains(value) || (0xF900...0xFAFF).contains(value) || (0xFE30...0xFE4F).contains(value)
                        || (0xFF00...0xFF60).contains(value) || (0xFFE0...0xFFE6).contains(value) || (0x20000...0x3FFFD).contains(value) {
                width += 2
            } else if first.properties.generalCategory == .control {
                continue
            } else {
                width += 1
            }
        }
        return width
    }

    // MARK: - Style

    /// Whether every row's pipes line up (by display width).
    static func isAligned(_ table: Table) -> Bool {
        let count = table.columnCount
        guard table.rows.allSatisfy({ $0.segments.count == count }) else { return false }
        let first = table.rows[0]
        guard first.leadingPipe || first.trailingPipe else { return false }
        for row in table.rows where row.leadingPipe != first.leadingPipe || row.trailingPipe != first.trailingPipe {
            return false
        }
        // The last column needn't be padded when there's no closing pipe.
        let checked = first.trailingPipe ? count : count - 1
        // Pipes that only line up because every cell is one character wide
        // (`|a|b|`) aren't a layout to keep: aligned tables pad their cells.
        for row in table.rows {
            for column in 0..<checked where (column > 0 || row.leadingPipe) && !(row.segments[column].hasPrefix(" ") && row.segments[column].hasSuffix(" ")) {
                return false
            }
        }
        for column in 0..<checked {
            let width = displayWidth(first.segments[column])
            for row in table.rows.dropFirst() where displayWidth(row.segments[column]) != width { return false }
        }
        return true
    }

    /// Spaces around a row's new cells: as most of its cells have them
    /// (a `|---|---|` delimiter under a padded header stays unpadded).
    static func padding(_ row: Row, default fallback: Int) -> Int {
        let inner = row.segments.enumerated().filter { ($0.offset > 0 || row.leadingPipe) && ($0.offset < row.segments.count - 1 || row.trailingPipe) }
        guard !inner.isEmpty else { return fallback }
        let padded = inner.filter { $0.element.hasPrefix(" ") || $0.element.hasSuffix(" ") }.count
        if padded == inner.count { return 1 }
        if padded == 0 { return 0 }
        return fallback
    }

    /// Spaces around new cells: 1 unless the header's cells have none.
    static func padding(_ table: Table) -> Int {
        let header = table.rows[0].segments
        let padded = header.filter { $0.hasPrefix(" ") || $0.hasSuffix(" ") }.count
        return padded * 2 >= header.count ? 1 : 0
    }

    /// The narrowest delimiter cell for an alignment (`-`, `:-`, `:-:`).
    static func minimumWidth(_ alignment: Alignment) -> Int {
        switch alignment {
        case .none: 1
        case .left, .right: 2
        case .center: 3
        }
    }

    static func delimiterText(_ alignment: Alignment, width: Int = 3) -> String {
        let width = max(width, minimumWidth(alignment))
        switch alignment {
        case .none: return String(repeating: "-", count: width)
        case .left: return ":" + String(repeating: "-", count: width - 1)
        case .right: return String(repeating: "-", count: width - 1) + ":"
        case .center: return ":" + String(repeating: "-", count: width - 2) + ":"
        }
    }

    /// Lays out every row so the pipes line up.
    static func realign(_ table: inout Table) {
        let count = table.columnCount
        // At least three dashes, unless the table already used fewer.
        var widths = (0..<count).map { column in
            max(min(3, table.rows[1].source(column).count), minimumWidth(table.alignments[column]))
        }
        for (position, row) in table.rows.enumerated() where position != 1 {
            for column in 0..<count { widths[column] = max(widths[column], displayWidth(row.source(column))) }
        }
        for position in table.rows.indices {
            var row = table.rows[position]
            var segments: [String] = []
            for column in 0..<count {
                if position == 1 {
                    segments.append(" " + delimiterText(table.alignments[column], width: widths[column]) + " ")
                } else {
                    let text = row.source(column)
                    let gap = widths[column] - displayWidth(text)
                    let padded: String
                    switch table.alignments[column] {
                    case .right: padded = String(repeating: " ", count: gap) + text
                    case .center: padded = String(repeating: " ", count: gap / 2) + text + String(repeating: " ", count: gap - gap / 2)
                    default: padded = text + String(repeating: " ", count: gap)
                    }
                    segments.append(" " + padded + " ")
                }
            }
            if !row.trailingPipe, let last = segments.last {
                // Nothing after the last cell without a closing pipe.
                segments[segments.count - 1] = String(last.reversed().drop { $0 == " " }.reversed())
            }
            if !row.leadingPipe, let first = segments.first { segments[0] = String(first.drop { $0 == " " }) }
            segments += row.segments.dropFirst(count)
            row.segments = segments
            table.rows[position] = row
        }
    }

    /// A row of new cells styled like the table's.
    static func newRow(_ sources: [String], like table: Table, pad: Int) -> Row {
        let model = table.rows.count > 2 ? table.rows[table.rows.count - 1] : table.rows[0]
        var row = Row(prefix: model.prefix, leadingPipe: table.rows[0].leadingPipe, segments: [],
                      trailingPipe: table.rows[0].trailingPipe, suffix: "")
        row.segments = sources.map { segment($0, pad: pad) }
        normalizeEdges(&row, pad: pad)
        return row
    }

    static func segment(_ source: String, pad: Int) -> String {
        let space = String(repeating: " ", count: pad)
        return source.isEmpty ? (pad > 0 ? " " : "") : space + source + space
    }

    /// Without an outer pipe, the outer cells carry no padding on that side
    /// (the row's prefix and suffix hold it), and the cells next to them keep
    /// theirs, so cells moved to or from the edge read cleanly.
    static func normalizeEdges(_ row: inout Row, pad: Int) {
        guard !row.segments.isEmpty else { return }
        if !row.leadingPipe {
            row.segments[0] = String(row.segments[0].drop { $0 == " " || $0 == "\t" })
            if row.segments.count > 1, pad > 0, !row.segments[1].hasPrefix(" ") { row.segments[1] = " " + row.segments[1] }
            if row.segments.count > 1, pad > 0, !row.segments[0].hasSuffix(" ") { row.segments[0] += " " }
        }
        if !row.trailingPipe {
            let last = row.segments.count - 1
            row.segments[last] = String(row.segments[last].reversed().drop { $0 == " " || $0 == "\t" }.reversed())
            if last > 0, pad > 0, !row.segments[last - 1].hasSuffix(" ") { row.segments[last - 1] += " " }
            if last > 0, pad > 0, !row.segments[last].hasPrefix(" ") { row.segments[last] = " " + row.segments[last] }
        }
    }
}

private extension String {
    func leftPadded(to length: Int) -> String {
        count >= length ? self : String(repeating: "0", count: length - count) + self
    }
}
