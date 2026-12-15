import Foundation

/// A CSV or TSV file as one table for the agent's table tools: the same
/// addressing as Markdown tables (`MarkdownTables`: columns by header or
/// number, rows by key, `where` filters, the key-column rule) and the same
/// operations where they make sense for plain cells: set_cells, add_rows,
/// delete_rows, move_row, sort, and add/rename/delete/move/fill a column.
///
/// The first record is the header. Cell values are plain text (no Markdown,
/// no `<br>`): they may hold delimiters, quotes and line breaks, and are
/// quoted only when they need it (RFC 4180), or always when the file quotes
/// every field. Writing keeps every untouched record byte for byte (its
/// quoting, its line break), and untouched fields of a changed record too;
/// new records use the file's most common line break; a missing final line
/// break stays missing. Records are read from the file's index only when an
/// operation needs them, so a 100,000-row file edits in well under a second.
///
/// Row keys match the key column's text ignoring case and runs of spaces
/// (cells are plain text, so no Markdown is stripped).
///
/// Pure (Foundation only), like the Markdown engine.
enum DelimitedTables {
    typealias Failure = MarkdownTables.Failure

    /// The operations a CSV takes (the Markdown-only ones are refused by name).
    static let operationNames = ["add_column", "rename_column", "delete_column", "move_column", "fill_column",
                                 "set_cells", "add_rows", "delete_rows", "move_row", "sort"]

    struct Field: Equatable {
        var value: String
        /// The field's source as read (quotes included); nil once changed.
        var raw: String?
    }

    struct Record {
        /// The record's number in the file as read, while it is unchanged
        /// (its fields are read from the index only when needed).
        var source: Int?
        /// Its fields, once changed.
        var edited: [Field]?
        /// The line break after it as read ("" for the last record).
        var eol: String
    }

    /// A parsed file: records point into the index until they change.
    struct File {
        let index: DelimitedIndex
        var records: [Record]
        /// After the last record: its line break, or "" when the file has none.
        var finalTerminator: String
        /// The most common line break, for new records.
        var eol: String
        /// Every field of the first records is quoted: new fields are too.
        var quoteAll: Bool

        var delimiter: UInt8 { index.delimiter }
        var bodyCount: Int { max(0, records.count - 1) }
        var columnCount: Int { records.indices.reduce(0) { max($0, fieldCount($1)) } }
        var header: [String] { records.isEmpty ? [] : (0..<fieldCount(0)).map { value(record: 0, column: $0) } }

        func fieldCount(_ record: Int) -> Int {
            if let edited = records[record].edited { return edited.count }
            return records[record].source.map(index.fieldCount(row:)) ?? 0
        }

        func value(record: Int, column: Int) -> String {
            if let edited = records[record].edited { return column < edited.count ? edited[column].value : "" }
            guard let source = records[record].source else { return "" }
            return index.value(row: source, column: column)
        }

        /// A body row's cell (0-based, after the header).
        func value(row: Int, column: Int) -> String { value(record: row + 1, column: column) }

        func fields(_ record: Int) -> [Field] {
            if let edited = records[record].edited { return edited }
            guard let source = records[record].source else { return [] }
            let first = Int(index.rowFirstField(source))
            return (first..<(first + index.fieldCount(row: source))).map { Field(value: index.value(field: $0), raw: index.raw(field: $0)) }
        }

        /// Changes a record's fields (reading them from the index first).
        mutating func edit(_ record: Int, _ change: (inout [Field]) -> Void) {
            var fields = fields(record)
            change(&fields)
            records[record].edited = fields
        }
    }

    // MARK: Reading and writing

    private static func lineBreak(_ index: DelimitedIndex, _ range: Range<Int>) -> String {
        switch range.count {
        case 0: return ""
        case 1: return index.bytes[index.bytes.startIndex + range.lowerBound] == 13 ? "\r" : "\n"
        case 2: return "\r\n"
        default: return index.string(range)
        }
    }

    static func parse(_ text: String, delimiter: UInt8) -> File {
        let index = DelimitedIndex.build(Data(text.utf8), delimiter: delimiter) ?? DelimitedIndex(bytes: Data(), delimiter: delimiter)
        var records: [Record] = []
        records.reserveCapacity(index.rowCount)
        var breaks: [String: Int] = [:]
        var finalTerminator = ""
        for row in 0..<index.rowCount {
            let terminator = lineBreak(index, index.record(row).terminator)
            if row == index.rowCount - 1 {
                finalTerminator = terminator
                records.append(Record(source: row, edited: nil, eol: ""))
            } else {
                breaks[terminator, default: 0] += 1
                records.append(Record(source: row, edited: nil, eol: terminator))
            }
        }
        if !finalTerminator.isEmpty { breaks[finalTerminator, default: 0] += 1 }
        let eol = breaks.max { $0.value < $1.value || ($0.value == $1.value && $0.key > $1.key) }?.key ?? "\n"
        // Quoting style: whether every field of the first records is quoted.
        var quoted = 0, sampled = 0
        for row in 0..<min(index.rowCount, 20) {
            let first = Int(index.rowFirstField(row))
            for field in first..<(first + index.fieldCount(row: row)) {
                sampled += 1
                if index.raw(field: field).hasPrefix("\"") { quoted += 1 }
            }
        }
        return File(index: index, records: records, finalTerminator: finalTerminator, eol: eol, quoteAll: sampled > 1 && quoted == sampled)
    }

    static func render(_ file: File) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(file.index.bytes.count + 1024)
        let delimiter = file.delimiter
        file.index.bytes.withUnsafeBytes { raw in
            for (position, record) in file.records.enumerated() {
                if let edited = record.edited {
                    for (column, field) in edited.enumerated() {
                        if column > 0 { out.append(delimiter) }
                        out.append(contentsOf: (field.raw ?? quote(field.value, delimiter: delimiter, always: file.quoteAll)).utf8)
                    }
                } else if let source = record.source {
                    out.append(contentsOf: UnsafeRawBufferPointer(rebasing: raw[file.index.record(source).content]))
                }
                if position < file.records.count - 1 {
                    out.append(contentsOf: (record.eol.isEmpty ? file.eol : record.eol).utf8)
                } else {
                    out.append(contentsOf: file.finalTerminator.utf8)
                }
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// A field as source: quoted when it holds the delimiter, a quote or a
    /// line break (or always), with quotes doubled.
    static func quote(_ value: String, delimiter: UInt8, always: Bool = false) -> String {
        let needs = always || value.utf8.contains { $0 == delimiter || $0 == 34 || $0 == 10 || $0 == 13 }
        guard needs else { return value }
        return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// The header as a Markdown table, for the engine's column and table
    /// addressing (rows are matched here, on the plain values).
    static func lookupTable(_ file: File, name: String?) -> MarkdownTables.Table {
        let count = max(file.columnCount, 1)
        let header = file.header
        let rows = [MarkdownTables.Row(prefix: "", leadingPipe: true,
                                       segments: (0..<count).map { $0 < header.count ? header[$0].replacingOccurrences(of: "|", with: "\\|") : "" },
                                       trailingPipe: true, suffix: ""),
                    MarkdownTables.Row(prefix: "", leadingPipe: true, segments: Array(repeating: "---", count: count), trailingPipe: true, suffix: "")]
        return MarkdownTables.Table(index: 1, startLine: 0, rows: rows, eols: [], alignments: Array(repeating: .none, count: count),
                                    quoteDepth: 0, name: name, nameLine: nil, headingPath: [])
    }

    /// For matching keys: lowercased, runs of whitespace as one space, trimmed.
    static func normalized(_ text: String) -> String {
        let lower = text.lowercased()
        guard lower.contains(where: { $0.isWhitespace }) else { return lower }
        return lower.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// Minimal edits between two texts: line hunks for small files, one
    /// trimmed hunk for large ones (where the whole file is written anyway).
    static func diff(_ old: String, _ new: String) -> (edits: [TextEdit], preview: [MarkdownTables.PreviewHunk]) {
        if old.utf8.count + new.utf8.count < 2_000_000 {
            return MarkdownTables.lineDiff(MarkdownTables.lines(of: old), MarkdownTables.lines(of: new))
        }
        let a = Array(old.utf8), b = Array(new.utf8)
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        // Whole UTF-8 sequences only.
        while head > 0, head < a.count, a[head] & 0xC0 == 0x80 { head -= 1 }
        while tail > 0, a[a.count - tail] & 0xC0 == 0x80 { tail -= 1 }
        guard head < a.count - tail || head < b.count - tail else { return ([], []) }
        let prefix = String(decoding: a[..<head], as: UTF8.self)
        let removed = String(decoding: a[head..<(a.count - tail)], as: UTF8.self)
        let added = String(decoding: b[head..<(b.count - tail)], as: UTF8.self)
        let edit = TextEdit(range: NSRange(location: prefix.utf16.count, length: removed.utf16.count), replacement: added)
        // The changed lines, for the preview.
        let lineStart = a[..<head].lastIndex(of: 10).map { $0 + 1 } ?? 0
        let line = a[..<head].reduce(0) { $0 + ($1 == 10 ? 1 : 0) } + 1
        func lines(_ bytes: [UInt8], _ end: Int) -> [String] {
            String(decoding: bytes[lineStart..<min(bytes.count, max(lineStart, end) + 400)], as: UTF8.self)
                .split(separator: "\n", omittingEmptySubsequences: false).prefix(3)
                .map { $0.count > 160 ? String($0.prefix(160)) + "…" : String($0) }
        }
        return ([edit], [MarkdownTables.PreviewHunk(line: line, before: lines(a, a.count - tail), after: lines(b, b.count - tail))])
    }

    // MARK: Applying

    /// Applies `operations` in order to the file's text, all or nothing.
    /// `name` labels the table in summaries (the file's name).
    static func apply(_ operations: [[String: Any]], to text: String, delimiter: UInt8, name: String) throws -> MarkdownTables.EditOutcome {
        guard !operations.isEmpty else { throw Failure("ops is empty: give at least one operation.") }
        var bench = Bench(file: parse(text, delimiter: delimiter), name: name)
        guard !bench.file.records.isEmpty else {
            throw Failure("\(name) is empty: a CSV needs a header row first. Write it (e.g. Name,Status) and retry.")
        }
        let version = MarkdownTables.fingerprint(text)
        var reports: [MarkdownTables.OperationReport] = []
        for (position, operation) in operations.enumerated() {
            let op = operation["op"] as? String ?? ""
            do {
                try checkSelector(operation["table"], version: version, bench: bench)
                try checkSelector(operation["tables"], version: version, bench: bench)
                guard operationNames.contains(op) else {
                    if MarkdownTables.operationNames.contains(op) {
                        throw Failure("\(op) isn't available for a CSV or TSV file (one table, plain cells: no alignment, names or new tables). Ops: \(operationNames.joined(separator: ", ")).")
                    }
                    throw Failure("unknown op \"\(op)\". Ops: \(operationNames.joined(separator: ", ")).")
                }
                reports.append(try bench.run(op, operation))
            } catch let failure as Failure {
                throw Failure("ops[\(position)] (\(op.isEmpty ? "no op" : op)): \(failure.message) Nothing was changed.")
            }
        }
        let newText = render(bench.file)
        let changes = diff(text, newText)
        return MarkdownTables.EditOutcome(text: newText, edits: changes.edits, operations: reports, preview: changes.preview,
                                          tables: [lookupTable(bench.file, name: name)])
    }

    /// A table selector is optional (the file is one table); given, it must
    /// pick it, and a version in it must be the file's.
    private static func checkSelector(_ selector: Any?, version: String, bench: Bench) throws {
        guard let selector, !(selector is NSNull) else { return }
        var stripped = selector
        if var object = selector as? [String: Any] {
            if let expected = object["version"] as? String, expected != version {
                throw Failure("\(bench.name) changed since you read it (version \(expected), now \(version)). Re-read it with tables_list and retry.")
            }
            object["version"] = nil
            stripped = object.isEmpty ? "all" : object
        }
        _ = try MarkdownTables.select(stripped, in: [bench.table], single: false)
    }

    /// The body rows (0-based) and columns a read asks for: `rows` (keys,
    /// indexes or filters), `where`, `columns` (headers or numbers), as
    /// `tables_read` takes them for notes.
    static func selection(_ input: [String: Any], in file: File, name: String) throws -> (rows: [Int], columns: [Int], table: MarkdownTables.Table) {
        var bench = Bench(file: file, name: name)
        let table = bench.table
        let columns = try (input["columns"] as? [Any]).map { try $0.map { try MarkdownTables.column($0, in: table) } } ?? Array(0..<file.columnCount)
        var rows = Array(0..<file.bodyCount)
        let key = table.keyColumn
        if let specs = input["rows"] as? [Any] {
            var picked: [Int] = []
            var seen = Set<Int>()
            for spec in specs {
                for row in try bench.rows(spec, keyColumn: key, many: true) where seen.insert(row).inserted { picked.append(row) }
            }
            rows = picked
        }
        if let filter = input["where"] {
            let matching = Set(try bench.rows(["where": filter], keyColumn: key, many: true))
            rows = rows.filter(matching.contains)
        }
        return (rows, columns, table)
    }

    struct Bench {
        var file: File
        let name: String
        /// The header as the engine's addressing reads it; refreshed after each op.
        private(set) var table: MarkdownTables.Table
        /// Body rows by normalized key, per key column; cleared after each op.
        private var keys: [Int: [String: [Int]]] = [:]

        init(file: File, name: String) {
            self.file = file
            self.name = name
            table = DelimitedTables.lookupTable(file, name: name)
        }

        mutating func run(_ op: String, _ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            defer {
                table = DelimitedTables.lookupTable(file, name: name)
                keys = [:]
            }
            switch op {
            case "add_column": return try addColumn(operation)
            case "rename_column": return try renameColumn(operation)
            case "delete_column": return try deleteColumn(operation)
            case "move_column": return try moveColumn(operation)
            case "fill_column": return try fillColumn(operation)
            case "set_cells": return try setCells(operation)
            case "add_rows": return try addRows(operation)
            case "delete_rows": return try deleteRows(operation)
            case "move_row": return try moveRow(operation)
            case "sort": return try sort(operation)
            default: throw Failure("unknown op \"\(op)\".")
            }
        }

        // MARK: Rows by key, index or filter

        private func column(_ spec: Any?) throws -> Int { try MarkdownTables.column(spec, in: table) }

        private func keyColumn(_ operation: [String: Any]) throws -> Int {
            guard let spec = operation["keyColumn"], !(spec is NSNull) else { return table.keyColumn }
            return try self.column(spec)
        }

        private func header(_ column: Int) -> String { column < table.headers.count ? table.headers[column] : SpreadsheetFile.columnName(column) }

        private mutating func rowsWithKey(_ key: String, column: Int) -> [Int] {
            if keys[column] == nil {
                var map: [String: [Int]] = [:]
                for row in 0..<file.bodyCount { map[DelimitedTables.normalized(file.value(row: row, column: column).trimmingCharacters(in: .whitespaces)), default: []].append(row) }
                keys[column] = map
            }
            return keys[column]?[DelimitedTables.normalized(key.trimmingCharacters(in: .whitespaces))] ?? []
        }

        private mutating func uniqueRow(_ key: String, column: Int) throws -> Int {
            let matches = rowsWithKey(key, column: column)
            if matches.count == 1 { return matches[0] }
            if matches.count > 1 {
                throw Failure("\(matches.count) rows in \(name) have \(header(column)) \"\(key)\" (rows \(matches.prefix(20).map { String($0 + 1) }.joined(separator: ", "))). Use {\"index\": n} or {\"key\": …, \"column\": <another column>}.")
            }
            let wanted = DelimitedTables.normalized(key)
            var near: [String] = []
            for row in 0..<min(file.bodyCount, 50_000) where near.count < 5 && !wanted.isEmpty {
                let value = file.value(row: row, column: column)
                let plain = DelimitedTables.normalized(value)
                if !plain.isEmpty, plain.contains(wanted) || wanted.contains(plain) { near.append(value) }
            }
            let some = (0..<min(file.bodyCount, 12)).map { file.value(row: $0, column: column) }
            throw Failure("no row in \(name) has \(header(column)) \"\(key)\"" + (near.isEmpty
                ? ". \(header(column)) values: \(some.map { "\"\($0)\"" }.joined(separator: ", "))\(file.bodyCount > 12 ? ", …" : "")."
                : ". Did you mean \(near.map { "\"\($0)\"" }.joined(separator: ", "))?"))
        }

        private func rowIndex(_ index: Int) throws -> Int {
            guard index >= 1, index <= file.bodyCount else {
                throw Failure("row \(index) is out of range; \(name) has \(file.bodyCount) body row\(file.bodyCount == 1 ? "" : "s") (1-based, after the header).")
            }
            return index - 1
        }

        /// Body rows (0-based) a row spec picks, as `MarkdownTables.rows` reads specs.
        mutating func rows(_ spec: Any, keyColumn: Int, many: Bool) throws -> [Int] {
            if let number = spec as? NSNumber, !MarkdownTables.isBool(number) { return [try rowIndex(number.intValue)] }
            if let key = spec as? String { return [try uniqueRow(key, column: keyColumn)] }
            guard let object = spec as? [String: Any] else { throw Failure("a row is a key (string), a 1-based index, or {\"key\"|\"index\"|\"where\": …}.") }
            if let index = MarkdownTables.intValue(object["index"]) { return [try rowIndex(index)] }
            if let key = object["key"] {
                let keyed = try object["column"].map { try self.column($0) } ?? keyColumn
                return [try uniqueRow(MarkdownTables.stringValue(key), column: keyed)]
            }
            let filter = object["where"] as? [String: Any] ?? object
            guard filter["column"] != nil else { throw Failure("a row filter needs \"column\" and one of \"equals\", \"contains\", \"empty\".") }
            let column = try self.column(filter["column"])
            let matches: [Int]
            if let equals = filter["equals"] {
                matches = rowsWithKey(MarkdownTables.stringValue(equals), column: column)
            } else if let contains = filter["contains"] {
                let wanted = DelimitedTables.normalized(MarkdownTables.stringValue(contains))
                matches = (0..<file.bodyCount).filter { DelimitedTables.normalized(file.value(row: $0, column: column)).contains(wanted) }
            } else if let empty = filter["empty"] as? Bool {
                matches = (0..<file.bodyCount).filter { file.value(row: $0, column: column).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == empty }
            } else {
                throw Failure("a row filter needs one of \"equals\", \"contains\", \"empty\".")
            }
            guard !matches.isEmpty else { throw Failure("no row in \(name) matches \(MarkdownTables.describe(filter)).") }
            if !many, matches.count > 1 {
                throw Failure("\(matches.count) rows in \(name) match \(MarkdownTables.describe(filter)) (rows \(matches.prefix(20).map { String($0 + 1) }.joined(separator: ", "))); pick one by index.")
            }
            return matches
        }

        // MARK: Cells

        /// Sets field `column` of record `record` (0 is the header), padding a short record.
        private mutating func set(record: Int, column: Int, _ value: String) {
            file.edit(record) { fields in
                while fields.count <= column { fields.append(Field(value: "", raw: nil)) }
                fields[column] = Field(value: value, raw: nil)
            }
        }

        /// Every record padded to `count` fields (before a column moves or is inserted).
        private mutating func pad(to count: Int) {
            for record in file.records.indices where file.fieldCount(record) < count {
                file.edit(record) { $0 += Array(repeating: Field(value: "", raw: nil), count: count - $0.count) }
            }
        }

        private mutating func setCells(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            var updates: [[String: Any]] = operation["updates"] as? [[String: Any]] ?? []
            if operation["row"] != nil, let values = operation["values"] as? [String: Any] {
                updates.append(["row": operation["row"]!, "values": values])
            }
            guard !updates.isEmpty else {
                throw Failure("needs \"updates\": [{\"row\": <key or index>, \"column\": <header>, \"value\": <text>}] (or {\"row\": …, \"values\": {column: value}}).")
            }
            let key = try keyColumn(operation)
            var touched = Set<Int>()
            var cells = 0
            for (position, update) in updates.enumerated() {
                do {
                    guard let rowSpec = update["row"] else { throw Failure("needs \"row\".") }
                    let row = try rows(rowSpec, keyColumn: key, many: false)[0]
                    var pairs: [(Any?, Any?)] = []
                    if let values = update["values"] as? [String: Any] {
                        pairs = values.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
                    } else {
                        guard update["column"] != nil else { throw Failure("needs \"column\" and \"value\" (or \"values\").") }
                        guard update.keys.contains("value") else { throw Failure("needs \"value\" (use \"\" to clear the cell).") }
                        pairs = [(update["column"], update["value"])]
                    }
                    for (columnSpec, value) in pairs {
                        let column = try self.column(columnSpec)
                        let text = MarkdownTables.stringValue(value)
                        guard text != file.value(row: row, column: column) else { continue }
                        set(record: row + 1, column: column, text)
                        touched.insert(row)
                        cells += 1
                    }
                } catch let failure as Failure {
                    throw Failure("updates[\(position)]: \(failure.message)")
                }
            }
            return MarkdownTables.OperationReport(op: "set_cells", summary: cells == 0 ? "\(name) already had those values"
                                                      : "Set \(cells) cell\(cells == 1 ? "" : "s") in \(name)",
                                                  tables: cells == 0 ? [] : [name], rowsChanged: touched.count, cellsChanged: cells)
        }

        private mutating func fillColumn(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            let onlyEmpty = operation["onlyEmpty"] as? Bool ?? false
            let hasValue = operation["value"] != nil
            let copyFrom = operation["copyFrom"]
            let find = operation["find"].map(MarkdownTables.stringValue)
            guard [hasValue, copyFrom != nil, find != nil].filter({ $0 }).count == 1 else {
                throw Failure("give exactly one of \"value\" (a constant), \"copyFrom\" (another column) or \"find\" with \"replace\" (literal text).")
            }
            if find != nil, operation["replace"] == nil { throw Failure("\"find\" needs \"replace\" (use \"\" to remove).") }
            if let find, find.isEmpty { throw Failure("\"find\" can't be empty.") }
            let column = try self.column(operation["column"])
            let source = try copyFrom.map { try self.column($0) }
            var cells = 0
            for row in 0..<file.bodyCount {
                let current = file.value(row: row, column: column)
                if onlyEmpty && !current.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                let updated: String
                if hasValue { updated = MarkdownTables.stringValue(operation["value"]) }
                else if let source { updated = file.value(row: row, column: source) }
                else { updated = current.replacingOccurrences(of: find!, with: MarkdownTables.stringValue(operation["replace"])) }
                guard updated != current else { continue }
                set(record: row + 1, column: column, updated)
                cells += 1
            }
            return MarkdownTables.OperationReport(op: "fill_column", summary: "Filled \(cells) cell\(cells == 1 ? "" : "s") of \(header(column)) in \(name)",
                                                  tables: cells == 0 ? [] : [name], rowsChanged: cells, cellsChanged: cells)
        }

        // MARK: Columns

        private mutating func addColumn(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            guard let rawName = operation["name"], !(rawName is NSNull), !MarkdownTables.stringValue(rawName).trimmingCharacters(in: .whitespaces).isEmpty else {
                throw Failure("needs \"name\".")
            }
            let title = MarkdownTables.stringValue(rawName)
            let ifExists = operation["ifExists"] as? String ?? "error"
            guard ["error", "skip"].contains(ifExists) else { throw Failure("ifExists must be \"error\" or \"skip\".") }
            if table.headers.contains(where: { MarkdownTables.normalize($0) == MarkdownTables.normalize(title) }) {
                if ifExists == "skip" {
                    return MarkdownTables.OperationReport(op: "add_column", summary: "Column \(title) was already in \(name)", tables: [],
                                                          notes: ["skipped (already had \(title)): \(name)"])
                }
                throw Failure("\(name) already has a column \"\(title)\". Pass \"ifExists\": \"skip\" to leave it alone.")
            }
            if operation["values"] != nil && !(operation["values"] is [String: Any]) {
                throw Failure("values must be an object mapping row keys to cell values, e.g. {\"Example Name\": \"text\"}.")
            }
            let defaultValue = operation["default"].map(MarkdownTables.stringValue) ?? ""
            let values = operation["values"] as? [String: Any] ?? [:]
            let key = try keyColumn(operation)
            let count = file.columnCount
            let position = try columnPosition(operation, count: count, moving: nil)
            var body = [String](repeating: defaultValue, count: file.bodyCount)
            for (rowKey, value) in values {
                body[try uniqueRow(rowKey, column: key)] = MarkdownTables.stringValue(value)
            }
            pad(to: position)
            for record in file.records.indices {
                file.edit(record) { $0.insert(Field(value: record == 0 ? title : body[record - 1], raw: nil), at: position) }
            }
            return MarkdownTables.OperationReport(op: "add_column", summary: "Added column \(title) to \(name)", tables: [name],
                                                  rowsChanged: file.bodyCount, cellsChanged: file.records.count)
        }

        private mutating func renameColumn(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            guard let to = operation["to"].map(MarkdownTables.stringValue), !to.trimmingCharacters(in: .whitespaces).isEmpty else { throw Failure("needs \"to\".") }
            let column = try self.column(operation["column"])
            if table.headers.enumerated().contains(where: { $0.offset != column && MarkdownTables.normalize($0.element) == MarkdownTables.normalize(to) }) {
                throw Failure("\(name) already has a column \"\(to)\".")
            }
            let old = header(column)
            set(record: 0, column: column, to)
            return MarkdownTables.OperationReport(op: "rename_column", summary: "Renamed column \(old) to \(to) in \(name)", tables: [name], cellsChanged: 1)
        }

        private mutating func deleteColumn(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            let column = try self.column(operation["column"])
            guard file.columnCount > 1 else { throw Failure("\(name) has only one column; a table needs at least one.") }
            let label = header(column)
            for record in file.records.indices where column < file.fieldCount(record) {
                file.edit(record) { fields in
                    fields.remove(at: column)
                    if fields.isEmpty { fields = [Field(value: "", raw: nil)] }
                }
            }
            return MarkdownTables.OperationReport(op: "delete_column", summary: "Deleted column \(label) from \(name)", tables: [name], rowsChanged: file.bodyCount)
        }

        private mutating func moveColumn(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            let column = try self.column(operation["column"])
            let label = header(column)
            let count = file.columnCount
            let target = try columnPosition(operation, count: count - 1, moving: column)
            guard target != column else {
                return MarkdownTables.OperationReport(op: "move_column", summary: "Column \(label) was already in place", tables: [])
            }
            pad(to: count)
            for record in file.records.indices {
                file.edit(record) { fields in
                    let field = fields.remove(at: column)
                    fields.insert(field, at: target)
                }
            }
            return MarkdownTables.OperationReport(op: "move_column", summary: "Moved column \(label) in \(name)", tables: [name], rowsChanged: file.bodyCount)
        }

        // MARK: Rows

        private mutating func addRows(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            guard let input = operation["rows"] as? [Any], !input.isEmpty else {
                throw Failure("needs \"rows\": a list of objects ({column: value}) or arrays of values in column order.")
            }
            let count = max(file.columnCount, 1)
            var records: [Record] = []
            for (position, item) in input.enumerated() {
                var values = [String](repeating: "", count: count)
                if let object = item as? [String: Any] {
                    for (columnSpec, value) in object {
                        do { values[try self.column(columnSpec)] = MarkdownTables.stringValue(value) }
                        catch let failure as Failure { throw Failure("rows[\(position)]: \(failure.message)") }
                    }
                } else if let list = item as? [Any] {
                    guard list.count <= count else {
                        throw Failure("rows[\(position)] has \(list.count) values but \(name) has \(count) columns (\(table.headers.joined(separator: ", "))).")
                    }
                    for (column, value) in list.enumerated() { values[column] = MarkdownTables.stringValue(value) }
                } else {
                    throw Failure("rows[\(position)] must be an object or an array.")
                }
                records.append(Record(source: nil, edited: values.map { Field(value: $0, raw: nil) }, eol: ""))
            }
            let at = try rowPosition(operation, defaultEnd: true, moving: nil)
            file.records.insert(contentsOf: records, at: at + 1)
            return MarkdownTables.OperationReport(op: "add_rows", summary: "Added \(records.count) row\(records.count == 1 ? "" : "s") to \(name)",
                                                  tables: [name], rowsChanged: records.count, cellsChanged: records.count * count)
        }

        private mutating func deleteRows(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            let key = try keyColumn(operation)
            var doomed = Set<Int>()
            if let list = operation["rows"] as? [Any] {
                for (position, spec) in list.enumerated() {
                    do { doomed.formUnion(try rows(spec, keyColumn: key, many: false)) }
                    catch let failure as Failure { throw Failure("rows[\(position)]: \(failure.message)") }
                }
            } else if let filter = operation["where"] {
                doomed.formUnion(try rows(["where": filter], keyColumn: key, many: true))
            } else if let spec = operation["row"] {
                doomed.formUnion(try rows(spec, keyColumn: key, many: false))
            } else {
                throw Failure("needs \"rows\" (keys or indexes) or \"where\" ({\"column\": …, \"equals\": …}).")
            }
            let removed = Set(doomed.map { $0 + 1 })
            file.records = file.records.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
            return MarkdownTables.OperationReport(op: "delete_rows", summary: "Deleted \(doomed.count) row\(doomed.count == 1 ? "" : "s") from \(name)",
                                                  tables: [name], rowsChanged: doomed.count)
        }

        private mutating func moveRow(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            let key = try keyColumn(operation)
            guard let spec = operation["row"] else { throw Failure("needs \"row\" (a key or index).") }
            let row = try rows(spec, keyColumn: key, many: false)[0]
            let target = try rowPosition(operation, defaultEnd: false, moving: row)
            let label = file.value(row: row, column: key)
            guard target != row else {
                return MarkdownTables.OperationReport(op: "move_row", summary: "Row \(label) was already there", tables: [])
            }
            let record = file.records.remove(at: row + 1)
            file.records.insert(record, at: target + 1)
            return MarkdownTables.OperationReport(op: "move_row", summary: "Moved row \(label) in \(name)", tables: [name], rowsChanged: 1)
        }

        private mutating func sort(_ operation: [String: Any]) throws -> MarkdownTables.OperationReport {
            var specs: [[String: Any]] = []
            if let list = operation["by"] as? [[String: Any]] { specs = list }
            else if let single = operation["by"] as? [String: Any] { specs = [single] }
            else if let column = operation["by"] as? String { specs = [["column": column]] }
            else if let column = operation["column"] { specs = [["column": column, "direction": operation["direction"] ?? "asc"]] }
            guard !specs.isEmpty else { throw Failure("needs \"by\": [{\"column\": …, \"direction\": \"asc\"|\"desc\", \"type\": \"auto\"|\"text\"|\"number\"|\"date\"|\"natural\"}].") }
            var comparators: [(column: Int, descending: Bool, type: MarkdownTables.SortType)] = []
            var columnValues: [[String]] = []
            var labels: [String] = []
            for spec in specs {
                let column = try self.column(spec["column"])
                let direction = (spec["direction"] as? String ?? "asc").lowercased()
                guard ["asc", "desc", "ascending", "descending"].contains(direction) else { throw Failure("direction must be \"asc\" or \"desc\".") }
                guard let requested = MarkdownTables.SortType(rawValue: (spec["type"] as? String ?? "auto").lowercased()) else {
                    throw Failure("type must be auto, text, natural, number or date.")
                }
                let values = (0..<file.bodyCount).map { file.value(row: $0, column: column).trimmingCharacters(in: .whitespacesAndNewlines) }
                comparators.append((column, direction.hasPrefix("desc"), try requested.resolved(for: values, column: header(column))))
                columnValues.append(values)
                labels.append(header(column) + (direction.hasPrefix("desc") ? " (descending)" : ""))
            }
            let keyed = (0..<file.bodyCount).map { row in
                (row, comparators.indices.map { MarkdownTables.SortKey(text: columnValues[$0][row], type: comparators[$0].type) })
            }
            let sorted = keyed.sorted { a, b in
                for (position, comparator) in comparators.enumerated() {
                    let order = MarkdownTables.SortKey.compare(a.1[position], b.1[position], descending: comparator.descending)
                    if order != .orderedSame { return order == .orderedAscending }
                }
                return a.0 < b.0
            }
            let by = labels.joined(separator: ", then ")
            guard sorted.map(\.0) != keyed.map(\.0) else {
                return MarkdownTables.OperationReport(op: "sort", summary: "Already sorted by \(by)", tables: [])
            }
            let body = Array(file.records.dropFirst())
            file.records = [file.records[0]] + sorted.map { body[$0.0] }
            return MarkdownTables.OperationReport(op: "sort", summary: "Sorted \(name) by \(by)", tables: [name], rowsChanged: file.bodyCount)
        }

        // MARK: Positions

        /// Where a column goes (0-based): `position` (1-based, "start", "end"), `after` / `before` a column, else the end.
        private func columnPosition(_ operation: [String: Any], count: Int, moving: Int?) throws -> Int {
            func adjusted(_ column: Int) -> Int { moving.map { column > $0 ? column - 1 : column } ?? column }
            if let after = operation["after"] {
                let column = try self.column(after)
                if column == moving { throw Failure("a column can't move after itself.") }
                return adjusted(column) + 1
            }
            if let before = operation["before"] {
                let column = try self.column(before)
                if column == moving { throw Failure("a column can't move before itself.") }
                return adjusted(column)
            }
            if let position = MarkdownTables.intValue(operation["position"]) {
                guard position >= 1, position <= count + 1 else { throw Failure("position must be between 1 and \(count + 1).") }
                return position - 1
            }
            if let text = operation["position"] as? String {
                switch text.lowercased() {
                case "start", "first": return 0
                case "end", "last": return count
                default: throw Failure("position must be a 1-based number, \"start\" or \"end\".")
                }
            }
            if moving != nil { throw Failure("needs where to move it: \"after\" or \"before\" a column, or \"position\".") }
            return count
        }

        /// Where rows go (0-based among body rows, counted without a row being moved).
        private mutating func rowPosition(_ operation: [String: Any], defaultEnd: Bool, moving: Int?) throws -> Int {
            let key = try keyColumn(operation)
            let count = file.bodyCount - (moving == nil ? 0 : 1)
            func adjusted(_ row: Int) -> Int { moving.map { row > $0 ? row - 1 : row } ?? row }
            if let after = operation["after"] {
                let row = try rows(after, keyColumn: key, many: false)[0]
                if row == moving { throw Failure("a row can't move after itself.") }
                return adjusted(row) + 1
            }
            if let before = operation["before"] {
                let row = try rows(before, keyColumn: key, many: false)[0]
                if row == moving { throw Failure("a row can't move before itself.") }
                return adjusted(row)
            }
            if let position = MarkdownTables.intValue(operation["position"]) {
                guard position >= 1, position <= count + 1 else { throw Failure("position must be between 1 and \(count + 1).") }
                return position - 1
            }
            if let text = operation["position"] as? String {
                switch text.lowercased() {
                case "start", "first", "top": return 0
                case "end", "last", "bottom": return count
                default: throw Failure("position must be a 1-based row number, \"start\" or \"end\".")
                }
            }
            guard defaultEnd else { throw Failure("needs where to move it: \"after\" or \"before\" a row, or \"position\".") }
            return count
        }
    }
}

extension DelimitedIndex {
    /// Record `row`'s first field (an index into the field arrays).
    func rowFirstField(_ row: Int) -> UInt32 { rowFirst[row] }
}
