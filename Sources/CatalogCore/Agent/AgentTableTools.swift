import Foundation

// Adapted from Sources/Catalog/Agent/NoteTableTools.swift: the same three
// tools, definitions and JSON results over the mirrored table engine
// (`MarkdownTables`), but acting on files only (`path` is required; there's
// no open editor buffer to route through) and scoped by `FileScope`.

enum AgentTableTools {
    static let defaultRowLimit = 100
    static let maxRowLimit = 500

    static let addressing = """
    Addressing. Tables: a 1-based index (3 or "#3"), the name from a `<!-- table: name -->` comment above it, or its \
    heading path ("Western > Tier 1"; a trailing part is enough when unique; add " #2" for the 2nd table in one \
    section). Bulk selectors pick many tables at once: "all", {"hasColumns": ["Name"]}, {"under": "Heading"}, \
    {"headers": [exact list]}, or a list of selectors; fields in one object combine. Columns: header text (case and \
    Markdown ignored) or a 1-based index. Rows: a key string matched against the key column's plain text (keyColumn \
    in tables_list: the first column headed Name/ID/Title/Key, else column 1; **Bold** or [links](…) match their \
    text), {"key": "…", "column": "Email"} to match another column, a 1-based body row index (3 or {"index": 3}), or \
    {"where": {"column": "Status", "equals"|"contains": "…"}} / {"where": {"column": …, "empty": true}}. Ambiguous \
    keys are errors listing the matching rows; nothing is guessed.
    """

    static let pathDescription = "The note, relative to the working directory."
    private static let selectorSchemas: [[String: Any]] = [["type": "integer"], ["type": "string"], ["type": "object"], ["type": "array"]]

    static var definitions: [(name: String, description: String, schema: [String: Any])] {
        [
            ("tables_list", """
             List the Markdown tables in a note without reading its text: for each, its index, ref (the handle to \
             use), name, heading path, line, columns, body row count, key column and version. Use this first for any \
             table task. With table + rows: true, also that table's rows (like tables_read). \(addressing)
             """, [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": pathDescription],
                    "table": ["description": "Only this table (index, name, heading path or selector).", "anyOf": selectorSchemas],
                    "rows": ["type": "boolean", "description": "With table: include its rows (up to limit)."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": maxRowLimit, "description": "Rows to include (default \(defaultRowLimit))."],
                ],
                "required": ["path"],
                "additionalProperties": false,
            ] as [String: Any]),
            ("tables_read", """
             Read one table's cells compactly: columns, then rows as [rowIndex, cell1, cell2, …] (cells are Markdown, \
             with \\| unescaped). Narrow it with columns, rows (keys or indexes), where, offset and limit (default \
             \(defaultRowLimit)); plain: true strips Markdown from cells. \(addressing)
             """, [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": pathDescription],
                    "table": ["description": "The table: index, name or heading path (see tables_list).", "anyOf": selectorSchemas],
                    "columns": ["type": "array", "items": ["anyOf": [["type": "string"], ["type": "integer"]]], "description": "Only these columns."],
                    "rows": ["type": "array", "items": ["anyOf": [["type": "string"], ["type": "integer"], ["type": "object"]]], "description": "Only these rows (keys or 1-based indexes)."],
                    "where": ["type": "object", "description": "Only rows matching {\"column\": …, \"equals\"|\"contains\": …} or {\"column\": …, \"empty\": true}."],
                    "offset": ["type": "integer", "minimum": 1, "description": "First body row to return (1-based)."],
                    "limit": ["type": "integer", "minimum": 1, "maximum": maxRowLimit],
                    "plain": ["type": "boolean", "description": "Strip Markdown from cells."],
                ],
                "required": ["path", "table"],
                "additionalProperties": false,
            ] as [String: Any]),
            ("tables_edit", """
             Change tables by stating the change: a list of ops applied in order, atomically (all or nothing; an error \
             names the op and why, and nothing is written). Never retype a table with edit_file or write_file. Cell \
             values are Markdown text: pipes are escaped for you and line breaks become <br>. Untouched rows and text \
             keep their exact bytes; aligned tables are re-padded. dryRun: true checks and previews without writing. \
             Pass a version from tables_list inside a table selector ({"ref": "…", "version": "…"}) or as fileVersion \
             to refuse the edit if the note changed since you read it.
             Ops ("tables" takes bulk selectors; "table" exactly one):
             - add_column {tables, name, after|before: column, position: n|"start"|"end", default, values: {rowKey: value}, keyColumn, align, ifExists: "error"|"skip"}
             - rename_column {tables, column, to}; delete_column {tables, column}; move_column {tables, column, after|before|position}
             - set_alignment {tables, column, align: left|center|right|none}
             - fill_column {tables, column, value | copyFrom: column | find + replace (literal text), onlyEmpty}
             - set_cells {table, updates: [{row, column, value} | {row, values: {column: value}}], keyColumn}
             - add_rows {table, rows: [{column: value} | [values in column order]], after|before: row, position}
             - delete_rows {table, rows: [row, …] | where: {column, equals|contains|empty}}
             - move_row {table, row, after|before: row, position}
             - sort {tables, by: [{column, direction: asc|desc, type: auto|text|natural|number|date}]} (stable; blanks last)
             - name_table {table, name} (writes <!-- table: name --> above it)
             - create_table {headers, rows, alignments, name, under: "Heading path" | afterTable: table | atLine: n}
             \(addressing)
             """, [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": pathDescription],
                    "ops": ["type": "array", "items": ["type": "object", "properties": ["op": ["type": "string", "enum": MarkdownTables.operationNames]],
                                                        "required": ["op"]],
                            "description": "Operations, applied in order."],
                    "dryRun": ["type": "boolean", "description": "Check and preview without writing."],
                    "fileVersion": ["type": "string", "description": "The note's version from tables_list; the edit is refused if it changed."],
                ],
                "required": ["path", "ops"],
                "additionalProperties": false,
            ] as [String: Any]),
        ]
    }

    static func label(tool: String, input: [String: Any]) -> String? {
        let file = (input["path"] as? String).map { ($0 as NSString).lastPathComponent } ?? "the note"
        switch tool {
        case "tables_list": return "Reading the tables in \(file)"
        case "tables_read":
            let table = input["table"].map(MarkdownTables.stringValue) ?? ""
            return "Reading table \(table.isEmpty ? "" : table + " ")in \(file)"
        case "tables_edit":
            let count = (input["ops"] as? [Any])?.count ?? 0
            return "Editing the tables in \(file)" + (count > 1 ? " · \(count) changes" : "") + (input["dryRun"] as? Bool == true ? " (dry run)" : "")
        default: return nil
        }
    }

    static let noteExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "txt", "text"]

    struct Note {
        var url: URL
        var display: String
        var data: Data
        var text: String
    }

    static func call(_ name: String, _ input: [String: Any], scope: FileScope) -> ToolOutcome {
        let summary = label(tool: name, input: input) ?? name
        do {
            switch name {
            case "tables_list": return try list(input, scope: scope)
            case "tables_read": return try read(input, scope: scope)
            case "tables_edit": return try edit(input, scope: scope)
            default: return .failure("Unknown tool \(name).", summary: name)
            }
        } catch let failure as MarkdownTables.Failure {
            return .failure(failure.message, summary: summary)
        } catch let escape as FileScope.Escape {
            return .failure("\(escape.path) \(escape.reason)", summary: "Refused \(escape.path)")
        } catch {
            return .failure(error.localizedDescription, summary: summary)
        }
    }

    static func note(_ input: [String: Any], scope: FileScope) throws -> Note {
        let raw = (input["path"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !raw.isEmpty else { throw MarkdownTables.Failure("needs \"path\": the note, relative to the working directory.") }
        let url = try scope.resolve(raw, allowRoot: false)
        let display = scope.relativePath(of: url)
        guard noteExtensions.contains(url.pathExtension.lowercased()) else { throw MarkdownTables.Failure("\(display) isn't a Markdown note (.md).") }
        guard CoordinatedFiles.exists(url) else { throw MarkdownTables.Failure("\(display) doesn't exist.") }
        let data = try CoordinatedFiles.read(url)
        guard let text = String(data: data, encoding: .utf8) else { throw MarkdownTables.Failure("\(display) isn't UTF-8 text.") }
        return Note(url: url, display: display, data: data, text: text)
    }

    static func tableSummary(_ table: MarkdownTables.Table) -> OrderedJSON {
        .obj([
            ("index", .int(table.index)),
            ("ref", .string(table.ref)),
            ("name", table.name.map(OrderedJSON.string)),
            ("heading", table.headingPath.isEmpty ? nil : .string(table.headingPath.joined(separator: " > "))),
            ("line", .int(table.startLine + 1)),
            ("columns", .strings(table.headers)),
            ("rows", .int(table.bodyCount)),
            ("keyColumn", .string(table.headers.indices.contains(table.keyColumn) ? table.headers[table.keyColumn] : "")),
            ("version", .string(table.version)),
        ])
    }

    static func rowsJSON(_ table: MarkdownTables.Table, columns: [Int], rows: [Int], plain: Bool) -> OrderedJSON {
        .array(rows.map { row in
            .array([.int(row + 1)] + columns.map { column in
                let value = table.value(row: row + 2, column: column)
                return .string(plain ? MarkdownTables.plainText(value) : value)
            })
        })
    }

    static func list(_ input: [String: Any], scope: FileScope) throws -> ToolOutcome {
        let note = try note(input, scope: scope)
        let tables = MarkdownTables.parse(note.text)
        var selected = Array(tables.indices)
        if let selector = input["table"] { selected = try MarkdownTables.select(selector, in: tables, single: false) }
        var pairs: [(String, OrderedJSON?)] = [
            ("path", .string(note.display)),
            ("fileVersion", .string(MarkdownTables.fingerprint(note.text))),
            ("count", .int(tables.count)),
            ("tables", .array(selected.map { tableSummary(tables[$0]) })),
        ]
        if input["rows"] as? Bool == true, selected.count == 1 {
            let table = tables[selected[0]]
            let limit = min(MarkdownTables.intValue(input["limit"]) ?? defaultRowLimit, maxRowLimit)
            pairs.append(("rows", rowsJSON(table, columns: Array(0..<table.columnCount), rows: Array(0..<min(table.bodyCount, limit)), plain: false)))
            if table.bodyCount > limit { pairs.append(("more", .string("\(table.bodyCount - limit) more rows: use tables_read with offset \(limit + 1)."))) }
        }
        return .text(OrderedJSON.obj(pairs).text,
                     summary: "Listed \(tables.count) table\(tables.count == 1 ? "" : "s") in \((note.display as NSString).lastPathComponent)",
                     path: note.display)
    }

    static func read(_ input: [String: Any], scope: FileScope) throws -> ToolOutcome {
        let note = try note(input, scope: scope)
        let tables = MarkdownTables.parse(note.text)
        guard let selector = input["table"] else { throw MarkdownTables.Failure("needs \"table\". Tables: \(MarkdownTables.catalog(tables)).") }
        let table = tables[try MarkdownTables.select(selector, in: tables, single: true)[0]]
        let columns = try (input["columns"] as? [Any]).map { try $0.map { try MarkdownTables.column($0, in: table) } } ?? Array(0..<table.columnCount)
        var rows = Array(0..<table.bodyCount)
        if let specs = input["rows"] as? [Any] {
            var picked: [Int] = []
            for spec in specs {
                for row in try MarkdownTables.rows(spec, in: table, keyColumn: table.keyColumn, many: true) where !picked.contains(row) { picked.append(row) }
            }
            rows = picked
        }
        if let filter = input["where"] {
            let matching = Set(try MarkdownTables.rows(["where": filter], in: table, keyColumn: table.keyColumn, many: true))
            rows = rows.filter(matching.contains)
        }
        let total = rows.count
        let offset = max((MarkdownTables.intValue(input["offset"]) ?? 1) - 1, 0)
        let limit = min(MarkdownTables.intValue(input["limit"]) ?? defaultRowLimit, maxRowLimit)
        let shown = Array(rows.dropFirst(offset).prefix(limit))
        let more = total - offset - shown.count
        let json = OrderedJSON.obj([
            ("path", .string(note.display)),
            ("table", tableSummary(table)),
            ("columns", .strings(columns.map { table.headers[$0] })),
            ("rows", rowsJSON(table, columns: columns, rows: shown, plain: input["plain"] as? Bool == true)),
            ("matched", .int(total)),
            ("more", more > 0 ? .string("\(more) more: use offset \(offset + shown.count + 1)") : nil),
        ])
        return .text(json.text, summary: "Read \(shown.count) row\(shown.count == 1 ? "" : "s") of \(table.ref)", path: note.display)
    }

    static func edit(_ input: [String: Any], scope: FileScope) throws -> ToolOutcome {
        guard let ops = input["ops"] as? [[String: Any]] else {
            throw MarkdownTables.Failure("needs \"ops\": a list of operations such as {\"op\": \"add_column\", …}.")
        }
        let dryRun = input["dryRun"] as? Bool == true
        let note = try note(input, scope: scope)
        if let expected = input["fileVersion"] as? String, expected != MarkdownTables.fingerprint(note.text) {
            throw MarkdownTables.Failure("\(note.display) changed since you read it (fileVersion \(expected), now \(MarkdownTables.fingerprint(note.text))). Re-read it with tables_list and retry.")
        }
        let outcome = try MarkdownTables.apply(ops, to: note.text)
        var written = false
        if !dryRun, outcome.changed {
            do {
                try CoordinatedFiles.write(Data(outcome.text.utf8), to: note.url, expected: note.data)
            } catch let conflict as CoordinatedFiles.Conflict {
                throw MarkdownTables.Failure((conflict.errorDescription ?? "") + " Re-read it and retry.")
            }
            written = true
        }
        let touched = Set(outcome.operations.flatMap(\.tables))
        let tables = outcome.tables.filter { touched.contains($0.ref) }
        let json = OrderedJSON.obj([
            ("summary", .string(outcome.summary)),
            ("applied", .bool(written)),
            ("dryRun", dryRun ? .bool(true) : nil),
            ("path", .string(note.display)),
            ("fileVersion", .string(MarkdownTables.fingerprint(written || dryRun ? outcome.text : note.text))),
            ("operations", .array(outcome.operations.map { report in
                .obj([
                    ("op", .string(report.op)),
                    ("summary", .string(report.summary)),
                    ("tables", report.tables.isEmpty ? nil : .strings(Array(report.tables.prefix(8)) + (report.tables.count > 8 ? ["… \(report.tables.count - 8) more"] : []))),
                    ("rowsChanged", report.rowsChanged > 0 ? .int(report.rowsChanged) : nil),
                    ("cellsChanged", report.cellsChanged > 0 ? .int(report.cellsChanged) : nil),
                    ("notes", report.notes.isEmpty ? nil : .strings(report.notes)),
                ])
            })),
            ("tables", tables.isEmpty ? nil : .array(tables.prefix(25).map { .obj([("index", .int($0.index)), ("ref", .string($0.ref)), ("version", .string($0.version))]) })),
            ("preview", outcome.preview.isEmpty ? nil : .array(outcome.preview.map { hunk in
                .obj([("line", .int(hunk.line)), ("before", .strings(hunk.before)), ("after", .strings(hunk.after))])
            })),
        ])
        let summary = dryRun ? "Checked (dry run): " + outcome.summary : (outcome.changed ? outcome.summary : "No change: " + outcome.summary)
        return .text(json.text, summary: summary, path: note.display)
    }
}
