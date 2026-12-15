import Foundation

/// A rectangular-ish table of text cells, as a spreadsheet viewer shows it:
/// rows of strings (rows may be shorter than `columnCount`; missing cells
/// are empty).
public struct TableGrid: Equatable, Sendable {
    public var rows: [[String]]
    public var columnCount: Int
    /// Rows were dropped past a limit.
    public var truncated: Bool

    public init(rows: [[String]], truncated: Bool = false) {
        self.rows = rows
        columnCount = rows.reduce(0) { max($0, $1.count) }
        self.truncated = truncated
    }

    public var rowCount: Int { rows.count }

    public subscript(row: Int, column: Int) -> String {
        guard rows.indices.contains(row) else { return "" }
        let cells = rows[row]
        return cells.indices.contains(column) ? cells[column] : ""
    }

    /// "A", "B", … "Z", "AA", …: a spreadsheet's column name.
    public static func columnName(_ index: Int) -> String {
        var index = index
        var name = ""
        repeat {
            name = String(UnicodeScalar(UInt8(65 + index % 26))) + name
            index = index / 26 - 1
        } while index >= 0
        return name
    }

    /// The inverse of `columnName`, from a cell reference such as "AB12"
    /// (letters only are read).
    public static func columnIndex(_ reference: Substring) -> Int? {
        var value = 0
        var any = false
        for scalar in reference.unicodeScalars {
            guard let ascii = scalar.isASCII ? UInt8(scalar.value) : nil else { break }
            let upper = ascii & ~0x20
            guard upper >= 65, upper <= 90 else { break }
            value = value * 26 + Int(upper - 64)
            any = true
        }
        return any ? value - 1 : nil
    }
}

/// CSV and TSV (RFC 4180, leniently): quoted fields with doubled quotes,
/// delimiters and line breaks inside quotes, CRLF / LF / CR line ends, a
/// UTF-8 or UTF-16 byte-order mark, Windows-1252 text that isn't UTF-8,
/// and the delimiter sniffed from the first lines (comma, tab, semicolon
/// or pipe). Works on bytes, so 100k rows parse in well under a second.
public enum DelimitedText {
    public struct Parsed: Equatable, Sendable {
        public var grid: TableGrid
        public var delimiter: UInt8
    }

    public static let candidates: [UInt8] = [UInt8(ascii: ","), UInt8(ascii: "\t"), UInt8(ascii: ";"), UInt8(ascii: "|")]

    /// Parses `data`. `delimiter` forces one; otherwise a `.tsv` /
    /// `.tab` `fileExtension` means tabs unless the text clearly says
    /// otherwise, and anything else is sniffed.
    public static func parse(_ data: Data, delimiter: UInt8? = nil, fileExtension: String? = nil, maxRows: Int = 2_000_000) -> Parsed {
        let bytes = utf8Bytes(data)
        let chosen = delimiter ?? sniff(bytes, preferTab: ["tsv", "tab"].contains(fileExtension?.lowercased() ?? ""))
        let (rows, truncated) = bytes.withUnsafeBufferPointer { records($0, delimiter: chosen, maxRows: maxRows) }
        return Parsed(grid: TableGrid(rows: rows, truncated: truncated), delimiter: chosen)
    }

    /// The text as UTF-8 bytes without a byte-order mark: UTF-16 (with a
    /// BOM) is converted, and bytes that aren't valid UTF-8 are read as
    /// Windows-1252 (Excel's "CSV" on Windows).
    public static func utf8Bytes(_ data: Data) -> [UInt8] {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) { return Array(data.dropFirst(3)) }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            let text = String(data: data, encoding: .utf16) ?? ""
            return Array(text.utf8)
        }
        let bytes = [UInt8](data)
        if String(validating: bytes, as: UTF8.self) != nil { return bytes }
        let text = String(data: data, encoding: .windowsCP1252) ?? String(decoding: bytes, as: UTF8.self)
        return Array(text.utf8)
    }

    /// The candidate that splits the first lines most consistently into
    /// more than one field (quotes respected). Commas when nothing does.
    public static func sniff(_ bytes: [UInt8], preferTab: Bool = false, sampleLines: Int = 30) -> UInt8 {
        let comma = UInt8(ascii: ","), tab = UInt8(ascii: "\t")
        // Count each candidate per line, outside quotes.
        var counts: [[Int]] = Array(repeating: [], count: candidates.count)
        var current = [Int](repeating: 0, count: candidates.count)
        var inQuotes = false
        var lines = 0
        var index = 0
        let quote = UInt8(ascii: "\""), lf = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r")
        var lineHasContent = false
        while index < bytes.count, lines < sampleLines {
            let byte = bytes[index]
            if byte == quote {
                inQuotes.toggle()
                lineHasContent = true
            } else if !inQuotes, byte == lf || byte == cr {
                if lineHasContent {
                    for c in counts.indices { counts[c].append(current[c]) }
                    lines += 1
                }
                current = [Int](repeating: 0, count: candidates.count)
                lineHasContent = false
            } else {
                lineHasContent = true
                if !inQuotes, let c = candidates.firstIndex(of: byte) { current[c] += 1 }
            }
            index += 1
        }
        if lineHasContent, lines < sampleLines { for c in counts.indices { counts[c].append(current[c]) } }
        var best: (delimiter: UInt8, score: Double) = (preferTab ? tab : comma, 0)
        for (c, perLine) in counts.enumerated() where !perLine.isEmpty {
            // The most common count, and how many lines share it.
            var frequency: [Int: Int] = [:]
            for count in perLine { frequency[count, default: 0] += 1 }
            guard let (mode, agreeing) = frequency.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key < $1.key }), mode > 0 else { continue }
            let consistency = Double(agreeing) / Double(perLine.count)
            var score = consistency * 10 + min(Double(mode), 9) / 10
            if preferTab, candidates[c] == tab { score += 0.5 }
            if score > best.score { best = (candidates[c], score) }
        }
        return best.delimiter
    }

    private static func records(_ bytes: UnsafeBufferPointer<UInt8>, delimiter: UInt8, maxRows: Int) -> ([[String]], Bool) {
        let quote = UInt8(ascii: "\""), lf = UInt8(ascii: "\n"), cr = UInt8(ascii: "\r")
        var rows: [[String]] = []
        var row: [String] = []
        var index = 0
        let count = bytes.count
        var columnsHint = 0
        var truncated = false

        func endRow() {
            rows.append(row)
            columnsHint = max(columnsHint, row.count)
            row = []
            row.reserveCapacity(columnsHint)
        }

        while index < count {
            if rows.count >= maxRows { truncated = true; break }
            // One field.
            if bytes[index] == quote {
                index += 1
                var field: [UInt8] = []
                var segmentStart = index
                while index < count {
                    if bytes[index] == quote {
                        if index + 1 < count, bytes[index + 1] == quote {
                            field.append(contentsOf: bytes[segmentStart...index])
                            index += 2
                            segmentStart = index
                            continue
                        }
                        break
                    }
                    index += 1
                }
                field.append(contentsOf: bytes[segmentStart..<min(index, count)])
                if index < count { index += 1 } // the closing quote
                // Anything between the closing quote and the delimiter is
                // kept (lenient, like spreadsheets).
                let tailStart = index
                while index < count, bytes[index] != delimiter, bytes[index] != lf, bytes[index] != cr { index += 1 }
                if index > tailStart { field.append(contentsOf: bytes[tailStart..<index]) }
                row.append(String(decoding: field, as: UTF8.self))
            } else {
                let start = index
                while index < count, bytes[index] != delimiter, bytes[index] != lf, bytes[index] != cr { index += 1 }
                row.append(String(decoding: UnsafeBufferPointer(rebasing: bytes[start..<index]), as: UTF8.self))
            }
            // What ended it.
            if index >= count { endRow(); break }
            let byte = bytes[index]
            index += 1
            if byte == delimiter {
                // A delimiter at the very end leaves one empty field.
                if index >= count { row.append(""); endRow() }
                continue
            }
            if byte == cr, index < count, bytes[index] == lf { index += 1 }
            endRow()
        }
        if !row.isEmpty { endRow() }
        return (rows, truncated)
    }

    /// Writes a grid back as RFC 4180 text (quoting fields that need it),
    /// with CRLF line ends. Used by tests and fixtures.
    public static func format(_ rows: [[String]], delimiter: Character = ",") -> String {
        rows.map { row in
            row.map { field in
                if field.contains(delimiter) || field.contains("\"") || field.contains("\n") || field.contains("\r") {
                    return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }
                return field
            }.joined(separator: String(delimiter))
        }.joined(separator: "\r\n") + "\r\n"
    }
}
