import Foundation

/// The table tools (`NoteTableTools`) on spreadsheet files: a CSV or TSV is
/// one table the agent lists, reads and edits (`DelimitedTables`), written
/// back in its own encoding and delimiter; an Excel workbook's sheets are
/// tables it can list and read (each sheet's first row is its header) but
/// not change. See `docs/spreadsheets.md`.
@MainActor enum SpreadsheetTableTools {

    /// The spreadsheet a call names (its `path`, or the open tab when it is
    /// one), or nil when the call is about a note.
    static func file(_ input: [String: Any], target: NoteToolTarget) throws -> URL? {
        let raw = (input["path"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let url: URL
        if raw.isEmpty {
            guard let open = target.openNote?.url, SpreadsheetFile.isSpreadsheet(open) else { return nil }
            url = open
        } else {
            let expanded = (raw as NSString).expandingTildeInPath
            let base = target.roots.first ?? AgentSession.defaultDirectory
            url = (expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : base.appendingPathComponent(expanded)).standardizedFileURL
            guard SpreadsheetFile.isSpreadsheet(url) else { return nil }
        }
        try NoteTableTools.checkInside(url, roots: target.roots)
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw MarkdownTables.Failure("\(NoteTableTools.display(url, roots: target.roots)) doesn't exist.")
        }
        return url
    }

    static func call(_ name: String, _ input: [String: Any], url: URL, target: NoteToolTarget) throws -> NoteToolResult {
        let display = NoteTableTools.display(url, roots: target.roots)
        switch name {
        case "tables_list": return try list(input, url: url, display: display)
        case "tables_read": return try read(input, url: url, display: display)
        case "tables_edit": return try edit(input, url: url, display: display)
        default: return NoteToolResult(text: "Unknown tool \(name).", isError: true, summary: name)
        }
    }

    // MARK: Reading the file

    /// A delimited file as read: its text, how it was stored, and its parse.
    struct Delimited {
        var data: Data
        var text: String
        var encoding: DelimitedText.Encoding
        var delimiter: UInt8
        var file: DelimitedTables.File
    }

    static func readDelimited(_ url: URL, display: String) throws -> Delimited {
        var result: Result<Data, Error> = .failure(MarkdownTables.Failure("Couldn’t read \(display)."))
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinationError { throw coordinationError }
        let data = try result.get()
        let decoded = DelimitedText.decode(data)
        let delimiter = DelimitedText.sniffDelimiter(decoded.bytes, format: SpreadsheetFormat(url: url) ?? .csv)
        let text = String(decoding: decoded.bytes, as: UTF8.self)
        return Delimited(data: data, text: text, encoding: decoded.encoding, delimiter: delimiter,
                         file: DelimitedTables.parse(text, delimiter: delimiter))
    }

    /// A workbook's sheets as delimited tables (first row the header), for reading.
    static func readWorkbook(_ url: URL) throws -> [(name: String, hidden: Bool, file: DelimitedTables.File)] {
        let workbook: XLSXReader.Workbook
        do { workbook = try XLSXReader.open(url) } catch let failure as XLSXReader.Failure { throw MarkdownTables.Failure(failure.message) }
        return try workbook.sheets.indices.map { index in
            let sheet = try workbook.sheet(index)
            var csv = ""
            for row in 0..<sheet.rowCount {
                csv += (0..<sheet.columnCount).map { DelimitedTables.quote(sheet.string(row: row, column: $0), delimiter: 44) }.joined(separator: ",") + "\n"
            }
            return (sheet.name, workbook.sheets[index].hidden, DelimitedTables.parse(csv, delimiter: 44))
        }
    }

    private static func summary(index: Int, ref: String, file: DelimitedTables.File, version: String, extra: [(String, OrderedJSON?)] = []) -> OrderedJSON {
        let table = DelimitedTables.lookupTable(file, name: ref)
        return .obj([
            ("index", .int(index)),
            ("ref", .string(ref)),
            ("columns", .strings(table.headers)),
            ("rows", .int(file.bodyCount)),
            ("keyColumn", .string(table.headers.indices.contains(table.keyColumn) ? table.headers[table.keyColumn] : "")),
            ("version", .string(version)),
        ] + extra)
    }

    private static func delimiterName(_ delimiter: UInt8) -> String {
        switch delimiter {
        case 9: "tab"
        case 59: "semicolon"
        case 124: "pipe"
        default: "comma"
        }
    }

    private static func rowsJSON(_ file: DelimitedTables.File, rows: [Int], columns: [Int]) -> OrderedJSON {
        .array(rows.map { row in .array([.int(row + 1)] + columns.map { .string(file.value(row: row, column: $0)) }) })
    }

    // MARK: tables_list

    static func list(_ input: [String: Any], url: URL, display: String) throws -> NoteToolResult {
        let fileName = url.lastPathComponent
        if SpreadsheetFormat(url: url) == .xlsx {
            let sheets = try readWorkbook(url)
            let version = fingerprint(try Data(contentsOf: url))
            let json = OrderedJSON.obj([
                ("path", .string(display)),
                ("format", .string("xlsx")),
                ("readOnly", .bool(true)),
                ("note", .string("An Excel workbook: each sheet is a table whose first row is its header. Read it with tables_read (table: the sheet's name); it can't be edited here.")),
                ("fileVersion", .string(version)),
                ("count", .int(sheets.count)),
                ("tables", .array(sheets.enumerated().map { summary(index: $0.offset + 1, ref: $0.element.name, file: $0.element.file, version: version,
                                                                   extra: [("hidden", $0.element.hidden ? .bool(true) : nil)]) })),
            ])
            return NoteToolResult(text: json.text, summary: "Listed \(sheets.count) sheet\(sheets.count == 1 ? "" : "s") in \(fileName)", url: url)
        }
        let sheet = try readDelimited(url, display: display)
        let version = MarkdownTables.fingerprint(sheet.text)
        var pairs: [(String, OrderedJSON?)] = [
            ("path", .string(display)),
            ("format", .string(SpreadsheetFormat(url: url)?.rawValue ?? "csv")),
            ("delimiter", .string(delimiterName(sheet.delimiter))),
            ("encoding", sheet.encoding == .utf8 ? nil : .string(sheet.encoding.rawValue)),
            ("note", .string("A CSV/TSV file is one table (ref \"\(fileName)\" or 1; \"table\" may be left out). Its first line is the header. Cells are plain text.")),
            ("fileVersion", .string(version)),
            ("count", .int(sheet.file.records.isEmpty ? 0 : 1)),
            ("tables", .array(sheet.file.records.isEmpty ? [] : [summary(index: 1, ref: fileName, file: sheet.file, version: version)])),
        ]
        if input["rows"] as? Bool == true, !sheet.file.records.isEmpty {
            let limit = min(MarkdownTables.intValue(input["limit"]) ?? NoteTableTools.defaultRowLimit, NoteTableTools.maxRowLimit)
            let count = min(sheet.file.bodyCount, limit)
            pairs.append(("rows", rowsJSON(sheet.file, rows: Array(0..<count), columns: Array(0..<sheet.file.columnCount))))
            if sheet.file.bodyCount > limit { pairs.append(("more", .string("\(sheet.file.bodyCount - limit) more rows: use tables_read with offset \(limit + 1)."))) }
        }
        return NoteToolResult(text: OrderedJSON.obj(pairs).text, summary: "Listed 1 table in \(fileName)", url: url)
    }

    // MARK: tables_read

    static func read(_ input: [String: Any], url: URL, display: String) throws -> NoteToolResult {
        let fileName = url.lastPathComponent
        let file: DelimitedTables.File
        var ref = fileName
        var index = 1
        let version: String
        if SpreadsheetFormat(url: url) == .xlsx {
            let sheets = try readWorkbook(url)
            version = fingerprint(try Data(contentsOf: url))
            let tables = sheets.enumerated().map { DelimitedTables.lookupTable($0.element.file, name: $0.element.name).with(index: $0.offset + 1) }
            let picked = try input["table"].map { try MarkdownTables.select($0, in: tables, single: true)[0] } ?? 0
            file = sheets[picked].file
            ref = sheets[picked].name
            index = picked + 1
        } else {
            let sheet = try readDelimited(url, display: display)
            version = MarkdownTables.fingerprint(sheet.text)
            if let selector = input["table"], !(selector is NSNull) {
                _ = try MarkdownTables.select(selector, in: [DelimitedTables.lookupTable(sheet.file, name: fileName)], single: true)
            }
            file = sheet.file
        }
        guard !file.records.isEmpty else { throw MarkdownTables.Failure("\(ref) is empty.") }
        let selection = try DelimitedTables.selection(input, in: file, name: ref)
        let total = selection.rows.count
        let offset = max((MarkdownTables.intValue(input["offset"]) ?? 1) - 1, 0)
        let limit = min(MarkdownTables.intValue(input["limit"]) ?? NoteTableTools.defaultRowLimit, NoteTableTools.maxRowLimit)
        let shown = Array(selection.rows.dropFirst(offset).prefix(limit))
        let more = total - offset - shown.count
        let json = OrderedJSON.obj([
            ("path", .string(display)),
            ("table", summary(index: index, ref: ref, file: file, version: version)),
            ("columns", .strings(selection.columns.map { selection.table.headers[$0] })),
            ("rows", rowsJSON(file, rows: shown, columns: selection.columns)),
            ("matched", .int(total)),
            ("more", more > 0 ? .string("\(more) more: use offset \(offset + shown.count + 1)") : nil),
        ])
        return NoteToolResult(text: json.text, summary: "Read \(shown.count) row\(shown.count == 1 ? "" : "s") of \(ref)", url: url)
    }

    // MARK: tables_edit

    static func edit(_ input: [String: Any], url: URL, display: String) throws -> NoteToolResult {
        let fileName = url.lastPathComponent
        guard SpreadsheetFormat(url: url)?.isDelimited == true else {
            throw MarkdownTables.Failure("\(display) is an Excel workbook, which the table tools only read (tables_list, tables_read). To change it, open it in Excel or Numbers, or write a CSV.")
        }
        guard let ops = input["ops"] as? [[String: Any]] else {
            throw MarkdownTables.Failure("needs \"ops\": a list of operations such as {\"op\": \"set_cells\", …}.")
        }
        let dryRun = input["dryRun"] as? Bool == true
        let sheet = try readDelimited(url, display: display)
        let version = MarkdownTables.fingerprint(sheet.text)
        if let expected = input["fileVersion"] as? String, expected != version {
            throw MarkdownTables.Failure("\(display) changed since you read it (fileVersion \(expected), now \(version)). Re-read it with tables_list and retry.")
        }
        let outcome = try DelimitedTables.apply(ops, to: sheet.text, delimiter: sheet.delimiter, name: fileName)
        var written = false
        if !dryRun, outcome.changed {
            try write(DelimitedText.encode(outcome.text, as: sheet.encoding), to: url, replacing: sheet.data, display: display)
            written = true
        }
        let newVersion = MarkdownTables.fingerprint(written || dryRun ? outcome.text : sheet.text)
        let json = OrderedJSON.obj([
            ("summary", .string(outcome.summary)),
            ("applied", .bool(written)),
            ("dryRun", dryRun ? .bool(true) : nil),
            ("path", .string(display)),
            ("fileVersion", .string(newVersion)),
            ("operations", .array(outcome.operations.map { report in
                .obj([
                    ("op", .string(report.op)),
                    ("summary", .string(report.summary)),
                    ("rowsChanged", report.rowsChanged > 0 ? .int(report.rowsChanged) : nil),
                    ("cellsChanged", report.cellsChanged > 0 ? .int(report.cellsChanged) : nil),
                    ("notes", report.notes.isEmpty ? nil : .strings(report.notes)),
                ])
            })),
            ("tables", .array([.obj([("index", .int(1)), ("ref", .string(fileName)), ("version", .string(newVersion))])])),
            ("preview", outcome.preview.isEmpty ? nil : .array(outcome.preview.map { hunk in
                .obj([("line", .int(hunk.line)), ("before", .strings(hunk.before)), ("after", .strings(hunk.after))])
            })),
        ])
        let summary = dryRun ? "Checked (dry run): " + outcome.summary : (outcome.changed ? outcome.summary : "No change: " + outcome.summary)
        return NoteToolResult(text: json.text, summary: summary, url: url)
    }

    /// Atomically, through `NSFileCoordinator`, refusing a change made since the read.
    static func write(_ data: Data, to url: URL, replacing original: Data, display: String) throws {
        var failure: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinationError) { writeURL in
            do {
                guard try Data(contentsOf: writeURL) == original else {
                    failure = MarkdownTables.Failure("\(display) changed on disk while the edit was being made. Re-read it and retry.")
                    return
                }
                try data.write(to: writeURL, options: .atomic)
            } catch {
                failure = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let failure { throw failure }
        NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: ["urls": [url]])
    }

    /// A file's bytes as a version (FNV-1a, 12 hex digits, as notes' versions).
    static func fingerprint(_ data: Data) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in data {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        let hex = String(hash, radix: 16)
        return String((String(repeating: "0", count: max(0, 16 - hex.count)) + hex).suffix(12))
    }
}

private extension MarkdownTables.Table {
    func with(index: Int) -> MarkdownTables.Table {
        var copy = self
        copy.index = index
        return copy
    }
}
