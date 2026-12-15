import Foundation

/// Spreadsheets Catalog shows in its own grid (`SpreadsheetPane`): CSV and
/// TSV files, and Excel workbooks (`.xlsx`, read with `XLSXReader`). Numbers
/// files and Excel 97–2004 workbooks (`.xls`) are documents instead, shown
/// through Quick Look (`DocumentFormat`), as is an `.xlsx` the reader can't
/// parse.
///
/// Pure (Foundation only): the grid's data, the agent's CSV table tools
/// (`DelimitedTables`) and the tests all use it off the main thread.
enum SpreadsheetFormat: String, CaseIterable {
    case csv, tsv, xlsx

    static let extensions: [String: SpreadsheetFormat] = ["csv": .csv, "tsv": .tsv, "xlsx": .xlsx, "xlsm": .xlsx]

    init?(url: URL) {
        guard let format = Self.extensions[url.pathExtension.lowercased()] else { return nil }
        self = format
    }

    var displayName: String {
        switch self {
        case .csv: "CSV"
        case .tsv: "TSV"
        case .xlsx: "Excel workbook"
        }
    }

    /// Plain text with a delimiter, which the agent's table tools can edit.
    var isDelimited: Bool { self != .xlsx }
}

enum SpreadsheetFile {
    static func isSpreadsheet(_ url: URL) -> Bool { SpreadsheetFormat(url: url) != nil }

    /// Column letters, as a spreadsheet heads its columns: 0 → A, 26 → AA.
    static func columnName(_ index: Int) -> String {
        var index = index
        var name = ""
        repeat {
            name.insert(Character(UnicodeScalar(UInt8(65 + index % 26))), at: name.startIndex)
            index = index / 26 - 1
        } while index >= 0
        return name
    }

    /// The 0-based column a letter reference names ("B12" → 1), or nil.
    static func columnIndex<S: Sequence>(letters: S) -> Int? where S.Element == UInt8 {
        var value = 0
        var any = false
        for byte in letters {
            let upper = byte & 0xDF
            guard upper >= 65, upper <= 90 else { break }
            value = value * 26 + Int(upper - 64)
            any = true
        }
        return any ? value - 1 : nil
    }
}

// MARK: - A sheet of cells

/// One grid of cells, as the viewer and the agent's tools read it. Rows and
/// columns are 0-based; for a CSV the first line is the header (its titles),
/// for a workbook the columns are lettered and every row is a body row.
protocol SheetSource: AnyObject, Sendable {
    var name: String { get }
    var rowCount: Int { get }
    var columnCount: Int { get }
    func title(ofColumn column: Int) -> String
    /// The number shown beside a row (a workbook's own row numbers).
    func rowLabel(_ row: Int) -> Int
    func string(row: Int, column: Int) -> String
    /// The cell's value as a number when it is one, for sorting and alignment.
    func number(row: Int, column: Int) -> Double?
    /// A width the file asks for, in points (a workbook's column widths).
    func preferredWidth(ofColumn column: Int) -> Double?
}

/// A CSV or TSV file's cells, read lazily from its bytes: the first record
/// is the header, the rest are rows.
final class DelimitedSheet: SheetSource, @unchecked Sendable {
    let name: String
    let index: DelimitedIndex
    let encoding: DelimitedText.Encoding
    /// False while the file is still being read (a partial index).
    let isComplete: Bool

    init(name: String, index: DelimitedIndex, encoding: DelimitedText.Encoding, isComplete: Bool = true) {
        self.name = name
        self.index = index
        self.encoding = encoding
        self.isComplete = isComplete
    }

    var rowCount: Int { max(0, index.rowCount - 1) }
    var columnCount: Int { index.columnCount }

    func title(ofColumn column: Int) -> String {
        let header = index.rowCount > 0 ? index.value(row: 0, column: column) : ""
        return header.isEmpty ? SpreadsheetFile.columnName(column) : header
    }

    func rowLabel(_ row: Int) -> Int { row + 1 }
    func string(row: Int, column: Int) -> String { index.value(row: row + 1, column: column) }
    func number(row: Int, column: Int) -> Double? { SheetNumber.parse(string(row: row, column: column)) }
    func preferredWidth(ofColumn column: Int) -> Double? { nil }
}

/// A workbook sheet's cells, already formatted for display (see `XLSXReader`).
final class CellSheet: SheetSource, @unchecked Sendable {
    let name: String
    let rowCount: Int
    let columnCount: Int
    /// Row-major, `rowCount × columnCount`.
    let values: [String]
    /// Parallel to `values`: the cell's number, NaN for text and blanks.
    let numbers: [Double]
    /// The sheet's own row numbers (1-based), for rows that have cells.
    let rowNumbers: [Int32]
    let widths: [Int: Double]

    init(name: String, rowCount: Int, columnCount: Int, values: [String], numbers: [Double], rowNumbers: [Int32], widths: [Int: Double]) {
        self.name = name
        self.rowCount = rowCount
        self.columnCount = columnCount
        self.values = values
        self.numbers = numbers
        self.rowNumbers = rowNumbers
        self.widths = widths
    }

    func title(ofColumn column: Int) -> String { SpreadsheetFile.columnName(column) }
    func rowLabel(_ row: Int) -> Int { row < rowNumbers.count ? Int(rowNumbers[row]) : row + 1 }
    func string(row: Int, column: Int) -> String { values[row * columnCount + column] }
    func number(row: Int, column: Int) -> Double? {
        let value = numbers[row * columnCount + column]
        return value.isNaN ? nil : value
    }
    func preferredWidth(ofColumn column: Int) -> Double? { widths[column] }
}

/// A sheet as text, for the clipboard and the assistant.
enum SheetText {
    /// A cell for tab-separated text: quoted when it holds a tab, a quote or a line break.
    static func cell(_ value: String) -> String {
        guard value.contains(where: { $0 == "\t" || $0 == "\"" || $0 == "\n" || $0 == "\r" }) else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// Rows as tab-separated text, the column titles first, cut at about `limit` characters.
    static func tsv(_ sheet: SheetSource, rows: Range<Int>? = nil, limit: Int = .max) -> String {
        var lines = [(0..<sheet.columnCount).map { cell(sheet.title(ofColumn: $0)) }.joined(separator: "\t")]
        var count = lines[0].count
        for row in rows ?? 0..<sheet.rowCount {
            let line = (0..<sheet.columnCount).map { cell(sheet.string(row: row, column: $0)) }.joined(separator: "\t")
            count += line.count + 1
            if count > limit { lines.append("… (\(sheet.rowCount - row) more rows)"); break }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Numbers in text

/// Reads a cell's text as a number for sorting and right alignment:
/// `1,234.5`, `-3`, `(12)`, `$4.50`, `€3`, `12%`, `1e-3`. Fast enough for
/// every visible cell on every draw (bytes, no regular expressions).
enum SheetNumber {
    static func parse(_ text: String) -> Double? {
        var utf8 = Array(text.utf8)
        // Trim spaces.
        while let last = utf8.last, last == 32 || last == 9 { utf8.removeLast() }
        var start = 0
        while start < utf8.count, utf8[start] == 32 || utf8[start] == 9 { start += 1 }
        guard start < utf8.count else { return nil }
        var bytes = utf8[start...]
        // Fast reject: the first byte must be a digit, a sign, a point, a parenthesis or a currency sign.
        guard let first = bytes.first, (48...57).contains(first) || first == 45 || first == 43 || first == 46 || first == 40
                || first == 36 || first == 0xE2 || first == 0xC2 else { return nil }
        var negative = false
        if bytes.first == 40, bytes.last == 41 { negative = true; bytes = bytes.dropFirst().dropLast() }
        if bytes.first == 45 { negative.toggle(); bytes = bytes.dropFirst() } else if bytes.first == 43 { bytes = bytes.dropFirst() }
        // Currency before the number: $, € (E2 82 AC), £ (C2 A3), ¥ (C2 A5).
        if bytes.first == 36 { bytes = bytes.dropFirst() }
        else if bytes.starts(with: [0xE2, 0x82, 0xAC]) { bytes = bytes.dropFirst(3) }
        else if bytes.starts(with: [0xC2, 0xA3]) || bytes.starts(with: [0xC2, 0xA5]) { bytes = bytes.dropFirst(2) }
        if bytes.first == 45, !negative { negative = true; bytes = bytes.dropFirst() }
        var percent = false
        if bytes.last == 37 { percent = true; bytes = bytes.dropLast() }
        guard !bytes.isEmpty else { return nil }
        var cleaned: [UInt8] = []
        cleaned.reserveCapacity(bytes.count)
        var digits = 0
        var seenPoint = false
        var seenExponent = false
        var previous: UInt8 = 0
        // Digits since a grouping comma (groups are three digits), or -1 before any.
        var group = -1
        for byte in bytes {
            switch byte {
            case 48...57:
                digits += 1
                if group >= 0, !seenPoint, !seenExponent { group += 1 }
                cleaned.append(byte)
            case 44: // a grouping comma, between digits, before any point
                guard !seenPoint, !seenExponent, (48...57).contains(previous), group == -1 || group == 3 else { return nil }
                group = 0
            case 46:
                guard !seenPoint, !seenExponent, group == -1 || group == 3 else { return nil }
                seenPoint = true
                cleaned.append(byte)
            case 69, 101:
                guard !seenExponent, digits > 0 else { return nil }
                seenExponent = true
                cleaned.append(byte)
            case 43, 45:
                guard previous == 69 || previous == 101 else { return nil }
                cleaned.append(byte)
            default:
                return nil
            }
            previous = byte
        }
        guard digits > 0, group == -1 || group == 3 || seenPoint || seenExponent, let value = Double(String(decoding: cleaned, as: UTF8.self)) else { return nil }
        let signed = negative ? -value : value
        return percent ? signed / 100 : signed
    }
}

// MARK: - Decoding delimited text

/// A delimited text file's bytes as UTF-8, whatever it was saved in: UTF-8
/// (with or without a byte-order mark), UTF-16 (with a mark, or recognised
/// by its zero bytes), else Windows Latin 1 (which reads any bytes).
struct DelimitedText {
    enum Encoding: String, Sendable {
        case utf8 = "UTF-8"
        case utf8BOM = "UTF-8 with BOM"
        case utf16LE = "UTF-16 LE"
        case utf16BE = "UTF-16 BE"
        case windowsLatin1 = "Windows Latin 1"
    }

    /// UTF-8, without any byte-order mark.
    let bytes: Data
    let encoding: Encoding

    static func decode(_ data: Data) -> DelimitedText {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            let body = Data(data.dropFirst(3))
            return DelimitedText(bytes: isValidUTF8(body) ? body : Data(String(decoding: body, as: UTF8.self).utf8), encoding: .utf8BOM)
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            let little = data.first == 0xFF
            let text = String(data: data.dropFirst(2), encoding: little ? .utf16LittleEndian : .utf16BigEndian) ?? ""
            return DelimitedText(bytes: Data(text.utf8), encoding: little ? .utf16LE : .utf16BE)
        }
        if let little = guessUTF16(data) {
            let text = String(data: data, encoding: little ? .utf16LittleEndian : .utf16BigEndian) ?? ""
            return DelimitedText(bytes: Data(text.utf8), encoding: little ? .utf16LE : .utf16BE)
        }
        if isValidUTF8(data) { return DelimitedText(bytes: data, encoding: .utf8) }
        let text = String(data: data, encoding: .windowsCP1252) ?? String(data: data, encoding: .isoLatin1) ?? ""
        return DelimitedText(bytes: Data(text.utf8), encoding: .windowsLatin1)
    }

    /// Text written back in the encoding it was read in (with its mark).
    static func encode(_ text: String, as encoding: Encoding) -> Data {
        switch encoding {
        case .utf8: return Data(text.utf8)
        case .utf8BOM: return Data([0xEF, 0xBB, 0xBF]) + Data(text.utf8)
        case .utf16LE: return Data([0xFF, 0xFE]) + (text.data(using: .utf16LittleEndian) ?? Data())
        case .utf16BE: return Data([0xFE, 0xFF]) + (text.data(using: .utf16BigEndian) ?? Data())
        case .windowsLatin1: return text.data(using: .windowsCP1252, allowLossyConversion: true) ?? Data(text.utf8)
        }
    }

    /// UTF-16 without a mark: text whose bytes alternate with zeros.
    private static func guessUTF16(_ data: Data) -> Bool? {
        let sample = data.prefix(4096)
        guard sample.count >= 4 else { return nil }
        var evenZeros = 0, oddZeros = 0
        for (offset, byte) in sample.enumerated() where byte == 0 {
            if offset % 2 == 0 { evenZeros += 1 } else { oddZeros += 1 }
        }
        let half = sample.count / 2
        if oddZeros > half * 4 / 10, evenZeros < half / 20 { return true }
        if evenZeros > half * 4 / 10, oddZeros < half / 20 { return false }
        return nil
    }

    /// A fast UTF-8 check (ASCII eight bytes at a time).
    static func isValidUTF8(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            let count = raw.count
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            var index = 0
            while index < count {
                if index + 8 <= count {
                    let word = UnsafeRawPointer(base + index).loadUnaligned(as: UInt64.self)
                    if word & 0x8080_8080_8080_8080 == 0 { index += 8; continue }
                }
                let byte = base[index]
                if byte < 0x80 { index += 1; continue }
                let length: Int
                if byte & 0xE0 == 0xC0, byte >= 0xC2 { length = 2 }
                else if byte & 0xF0 == 0xE0 { length = 3 }
                else if byte & 0xF8 == 0xF0, byte <= 0xF4 { length = 4 }
                else { return false }
                guard index + length <= count else { return false }
                for next in 1..<length where base[index + next] & 0xC0 != 0x80 { return false }
                if length == 3 {
                    let second = base[index + 1]
                    if byte == 0xE0 && second < 0xA0 || byte == 0xED && second >= 0xA0 { return false }
                } else if length == 4 {
                    let second = base[index + 1]
                    if byte == 0xF0 && second < 0x90 || byte == 0xF4 && second >= 0x90 { return false }
                }
                index += length
            }
            return true
        }
    }

    /// The delimiter: a tab for TSV; for CSV whichever of `,` `;` tab `|`
    /// splits the first lines most consistently (outside quotes), else a comma.
    static func sniffDelimiter(_ bytes: Data, format: SpreadsheetFormat) -> UInt8 {
        let candidates: [UInt8] = [44, 59, 9, 124]
        var perLine: [[Int]] = []
        var counts = [Int](repeating: 0, count: candidates.count)
        var inQuotes = false
        var lines = 0
        for byte in bytes.prefix(65_536) {
            if byte == 34 { inQuotes.toggle(); continue }
            if inQuotes { continue }
            if byte == 10 || byte == 13 {
                if counts.contains(where: { $0 > 0 }) || !perLine.isEmpty { perLine.append(counts) }
                counts = [Int](repeating: 0, count: candidates.count)
                lines += 1
                if lines >= 50 { break }
                continue
            }
            if let position = candidates.firstIndex(of: byte) { counts[position] += 1 }
        }
        if counts.contains(where: { $0 > 0 }) { perLine.append(counts) }
        if format == .tsv {
            // A .tsv is tab-separated unless it plainly isn't.
            let tabs = perLine.reduce(0) { $0 + $1[2] }
            return tabs > 0 || perLine.isEmpty ? 9 : sniffed(perLine, candidates) ?? 9
        }
        return sniffed(perLine, candidates) ?? 44
    }

    private static func sniffed(_ perLine: [[Int]], _ candidates: [UInt8]) -> UInt8? {
        guard !perLine.isEmpty else { return nil }
        var best: (score: Double, delimiter: UInt8)?
        for (position, candidate) in candidates.enumerated() {
            let counts = perLine.map { $0[position] }
            guard counts.contains(where: { $0 > 0 }) else { continue }
            // The most common count per line, and how many lines share it.
            var frequency: [Int: Int] = [:]
            for count in counts where count > 0 { frequency[count, default: 0] += 1 }
            guard let mode = frequency.max(by: { $0.value < $1.value || ($0.value == $1.value && $0.key < $1.key) }) else { continue }
            let consistency = Double(mode.value) / Double(counts.count)
            let score = consistency * 10 + min(Double(mode.key), 9) / 10
            if best.map({ score > $0.score }) ?? true { best = (score, candidate) }
        }
        return best?.delimiter
    }
}

// MARK: - The record index

/// Where every field of a delimited file lies in its UTF-8 bytes (RFC 4180:
/// quoted fields may hold delimiters, `""` and line breaks; records end at
/// LF, CRLF or CR). Values are only decoded when asked for, so a file of
/// millions of cells costs eight bytes a cell. Lenient: text after a closing
/// quote is kept, and an unclosed quote runs to the end of the file.
struct DelimitedIndex: Sendable {
    static let quoteFlag: UInt32 = 0x8000_0000
    /// Files at least this large aren't indexed (offsets are 31-bit).
    static let byteLimit = Int(Int32.max)

    let bytes: Data
    let delimiter: UInt8
    /// Each field's first byte (its opening quote, when quoted).
    private(set) var fieldStart: [UInt32] = []
    /// Each field's end (after its closing quote); `quoteFlag` set when quoted.
    private(set) var fieldEnd: [UInt32] = []
    /// Each record's first field.
    private(set) var rowFirst: [UInt32] = []
    private(set) var columnCount = 0
    /// How far the bytes have been read (all of them once complete).
    private(set) var parsedBytes = 0

    var rowCount: Int { rowFirst.count }

    init(bytes: Data, delimiter: UInt8) {
        self.bytes = bytes
        self.delimiter = delimiter
    }

    /// Indexes `bytes`. `checkpoint` is called with the index so far every
    /// `checkpointRows` records (and may return false to stop: nil is returned).
    static func build(_ bytes: Data, delimiter: UInt8, checkpointRows: Int = 0,
                      checkpoint: ((DelimitedIndex) -> Bool)? = nil) -> DelimitedIndex? {
        var index = DelimitedIndex(bytes: bytes, delimiter: delimiter)
        guard bytes.count < byteLimit else { return nil }
        let completed = bytes.withUnsafeBytes { raw -> Bool in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            let n = raw.count
            // A rough reservation: about one field per eight bytes.
            index.fieldStart.reserveCapacity(min(n / 8 + 16, 1 << 24))
            index.fieldEnd.reserveCapacity(min(n / 8 + 16, 1 << 24))
            let quote: UInt8 = 34, lf: UInt8 = 10, cr: UInt8 = 13
            let delimiter = index.delimiter
            var i = 0
            var nextCheckpoint = checkpointRows > 0 ? checkpointRows : Int.max
            while i < n {
                index.rowFirst.append(UInt32(index.fieldStart.count))
                var fields = 0
                while true {
                    let start = i
                    var quoted = false
                    if i < n, p[i] == quote {
                        quoted = true
                        i += 1
                        while i < n {
                            if p[i] == quote {
                                if i + 1 < n, p[i + 1] == quote { i += 2; continue }
                                i += 1
                                break
                            }
                            i += 1
                        }
                    }
                    while i < n {
                        let byte = p[i]
                        if byte == delimiter || byte == lf || byte == cr { break }
                        i += 1
                    }
                    index.fieldStart.append(UInt32(start))
                    index.fieldEnd.append(UInt32(i) | (quoted ? quoteFlag : 0))
                    fields += 1
                    if i < n, p[i] == delimiter { i += 1; continue }
                    if i < n { i += p[i] == cr && i + 1 < n && p[i + 1] == lf ? 2 : 1 }
                    break
                }
                if fields > index.columnCount { index.columnCount = fields }
                if index.rowFirst.count >= nextCheckpoint, let checkpoint {
                    index.parsedBytes = i
                    if !checkpoint(index) { return false }
                    nextCheckpoint = index.rowFirst.count * 4
                }
            }
            index.parsedBytes = n
            return true
        }
        return completed ? index : nil
    }

    /// How many fields record `row` has.
    func fieldCount(row: Int) -> Int {
        let first = Int(rowFirst[row])
        let next = row + 1 < rowFirst.count ? Int(rowFirst[row + 1]) : fieldStart.count
        return next - first
    }

    /// Field `column` of record `row`, decoded ("" past the record's end).
    func value(row: Int, column: Int) -> String {
        guard row < rowFirst.count, column < fieldCount(row: row) else { return "" }
        return value(field: Int(rowFirst[row]) + column)
    }

    func value(field: Int) -> String {
        let start = Int(fieldStart[field])
        let end = Int(fieldEnd[field] & ~Self.quoteFlag)
        let quoted = fieldEnd[field] & Self.quoteFlag != 0
        return bytes.withUnsafeBytes { raw -> String in
            guard start < end else { return "" }
            if !quoted { return String(decoding: UnsafeRawBufferPointer(rebasing: raw[start..<end]), as: UTF8.self) }
            var out: [UInt8] = []
            out.reserveCapacity(end - start)
            var i = start + 1
            var inQuotes = true
            while i < end {
                let byte = raw[i]
                if inQuotes, byte == 34 {
                    if i + 1 < end, raw[i + 1] == 34 { out.append(34); i += 2; continue }
                    inQuotes = false
                    i += 1
                    continue
                }
                out.append(byte)
                i += 1
            }
            return String(decoding: out, as: UTF8.self)
        }
    }

    /// A field's source, quotes and all.
    func raw(field: Int) -> String {
        let start = Int(fieldStart[field])
        let end = Int(fieldEnd[field] & ~Self.quoteFlag)
        return bytes.withUnsafeBytes { String(decoding: UnsafeRawBufferPointer(rebasing: $0[start..<max(start, end)]), as: UTF8.self) }
    }

    /// Record `row`'s bytes (without its line break) and its line break.
    func record(_ row: Int) -> (content: Range<Int>, terminator: Range<Int>) {
        let first = Int(rowFirst[row])
        let last = first + fieldCount(row: row) - 1
        let start = Int(fieldStart[first])
        let end = Int(fieldEnd[last] & ~Self.quoteFlag)
        let next = row + 1 < rowFirst.count ? Int(fieldStart[Int(rowFirst[row + 1])]) : parsedBytes
        return (start..<end, end..<max(end, next))
    }

    /// Whether record `row` could hold `needle` (lowercased ASCII, no quote)
    /// when cells are searched ignoring case and accents: its bytes hold it
    /// ignoring ASCII case, or it has non-ASCII text (where an accent could
    /// hide a match). Lets find skip decoding most rows.
    func mightContain(row: Int, needle: [UInt8]) -> Bool {
        guard row < rowFirst.count, let first = needle.first else { return true }
        let content = record(row).content
        return bytes.withUnsafeBytes { raw -> Bool in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return true }
            var i = content.lowerBound
            let last = content.upperBound - needle.count
            while i < content.upperBound {
                let byte = p[i]
                if byte >= 0x80 { return true }
                if i <= last, (byte | (byte >= 65 && byte <= 90 ? 0x20 : 0)) == first {
                    var matched = true
                    for offset in 1..<needle.count {
                        let other = p[i + offset]
                        if other >= 0x80 { return true }
                        if (other | (other >= 65 && other <= 90 ? 0x20 : 0)) != needle[offset] { matched = false; break }
                    }
                    if matched { return true }
                }
                i += 1
            }
            return false
        }
    }

    func string(_ range: Range<Int>) -> String {
        bytes.withUnsafeBytes { String(decoding: UnsafeRawBufferPointer(rebasing: $0[range]), as: UTF8.self) }
    }
}
