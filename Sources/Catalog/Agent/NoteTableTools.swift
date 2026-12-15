import Foundation

/// A window whose open notes the table tools can change in place: an edit
/// to a note open there goes through its buffer, as one undo step.
@MainActor protocol NoteBufferHost: AnyObject {
    /// The window's Markdown tabs.
    var noteDocuments: [Document] { get }
    /// Applies `edits` (UTF-16 ranges in the buffer's current text) as one
    /// undoable step named `actionName`, keeping the scroll position, then
    /// saves a named note. False if the buffer changed shape underneath.
    func applyAgentTableEdit(_ doc: Document, edits: [TextEdit], actionName: String) -> Bool
    /// Folds a change on disk into the buffer before the tools read it.
    func prepareForAgentEdit(_ doc: Document)
}

/// One note window's table tools: where paths may point, and the note that
/// was open when the message was sent (so an untitled note is reachable).
@MainActor final class NoteToolTarget {
    /// Routes MCP requests here: `/mcp/<id>`.
    let id = UUID().uuidString
    weak var host: NoteBufferHost?
    /// Folders the tools may touch: the run's working directory and the open note's folder.
    var roots: [URL] = []
    weak var openNote: Document?

    init(host: NoteBufferHost) { self.host = host }
}

/// The note windows and their tools on the shared MCP server.
@MainActor final class NoteTableHub {
    static let shared = NoteTableHub(server: .shared)

    let server: AgentToolServer
    private struct WeakHost { weak var host: NoteBufferHost? }
    private var hosts: [WeakHost] = []
    private var targets: [ObjectIdentifier: NoteToolTarget] = [:]

    init(server: AgentToolServer) { self.server = server }

    /// Every note window registers, so an edit finds a note open in any of them.
    func register(_ host: NoteBufferHost) {
        hosts = hosts.filter { $0.host != nil && $0.host !== host }
        hosts.append(WeakHost(host: host))
    }

    /// The open tab showing `url`, in any window.
    func liveDocument(for url: URL) -> (doc: Document, host: NoteBufferHost)? {
        let wanted = url.standardizedFileURL.resolvingSymlinksInPath().path
        for entry in hosts {
            guard let host = entry.host else { continue }
            for doc in host.noteDocuments where doc.url?.standardizedFileURL.resolvingSymlinksInPath().path == wanted {
                return (doc, host)
            }
        }
        return nil
    }

    /// The host showing `doc`.
    func host(of doc: Document) -> NoteBufferHost? {
        hosts.compactMap(\.host).first { $0.noteDocuments.contains { $0 === doc } }
    }

    /// The tools a note window lends the runs started from it.
    func windowTools(for host: NoteBufferHost, roots: [URL], openNote: Document?) -> AgentWindowTools {
        register(host)
        let key = ObjectIdentifier(host)
        let target = targets[key] ?? NoteToolTarget(host: host)
        targets = targets.filter { $0.value.host != nil }
        targets[key] = target
        target.roots = roots
        target.openNote = openNote
        server.register(target, id: target.id)
        return AgentWindowTools(
            serverKey: NoteTableTools.serverKey,
            server: { [weak self, weak target] in
                guard let self, let target else { throw MarkdownTables.Failure("the window has closed") }
                return try await self.server.resolvedServer(id: target.id, key: NoteTableTools.serverKey, name: NoteTableTools.displayName)
            },
            definitions: NoteTableTools.apiTools,
            call: { [weak target] name, input in
                guard let target else { return .failure("The window has closed.", summary: name) }
                let result = await NoteTableTools.call(name, input, target: target)
                return ToolOutcome(content: result.apiContent, isError: result.isError, summary: result.summary, url: result.url)
            },
            instructions: { backend in NoteTableTools.instructions(for: backend) })
    }

    func target(for host: NoteBufferHost) -> NoteToolTarget? { targets[ObjectIdentifier(host)] }
}

extension NoteToolTarget: MCPToolProvider {
    var mcpTools: [[String: Any]] { NoteTableTools.mcpTools }
    var mcpInstructions: String {
        "Tools for the Markdown tables in the user's notes and for CSV/TSV files (and reading Excel workbooks): tables_list, tables_read, tables_edit (atomic batches, one undo step in an open tab)."
    }
    var mcpServerInfo: (name: String, title: String) { (NoteTableTools.serverKey, "Catalog note tables") }

    func callTool(_ name: String, arguments: [String: Any]) async -> (content: [[String: Any]], isError: Bool) {
        let result = await NoteTableTools.call(name, arguments, target: self)
        return (result.mcpContent, result.isError)
    }
}

/// What a table tool returns: JSON text for the agent and a transcript line.
struct NoteToolResult {
    var text: String
    var isError = false
    var summary: String
    var url: URL?

    var mcpContent: [[String: Any]] { [["type": "text", "text": text]] }
    var apiContent: [[String: Any]] { [["type": "text", "text": text]] }
}

/// The assistant's table tools for Markdown notes, shared by the in-app MCP
/// server (Claude Code, Codex) and the Messages API loop. See
/// `docs/agent-tables.md`.
@MainActor enum NoteTableTools {
    nonisolated static let serverKey = "catalog-notes"
    nonisolated static let displayName = "Notes"
    nonisolated static let names = ["tables_list", "tables_read", "tables_edit"]

    /// The summary line a result carries ("Added column Notes to 22 tables"),
    /// for the transcript when a CLI ran the tool.
    nonisolated static func summary(fromResultContent content: Any?) -> String? {
        let blocks = content as? [[String: Any]] ?? []
        let text = (content as? String) ?? blocks.first { $0["type"] as? String == "text" }?["text"] as? String
        guard let text, let data = text.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let summary = json["summary"] as? String {
            return json["dryRun"] as? Bool == true ? "Checked (dry run): " + summary : summary
        }
        if let tables = json["tables"] as? [Any], let path = json["path"] as? String, json["count"] != nil {
            let count = json["count"] as? Int ?? tables.count
            return "Listed \(count) table\(count == 1 ? "" : "s") in \((path as NSString).lastPathComponent)"
        }
        if let table = json["table"] as? [String: Any], let rows = json["rows"] as? [Any] {
            return "Read \(rows.count) row\(rows.count == 1 ? "" : "s") of \(table["ref"] as? String ?? "a table")"
        }
        return nil
    }
    static let defaultRowLimit = 100
    static let maxRowLimit = 500

    // MARK: Definitions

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

    static let pathDescription = "The note (or a .csv/.tsv file, or an .xlsx to read), relative to the working directory or absolute. Omit for the note or spreadsheet open in the user's tab (including an unsaved note)."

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
                "required": ["table"],
                "additionalProperties": false,
            ] as [String: Any]),
            ("tables_edit", """
             Change tables by stating the change: a list of ops applied in order, atomically (all or nothing; an error \
             names the op and why, and nothing is written), as ONE undo step in the user's open tab. Never retype a \
             table with Edit or a script. Cell values are Markdown text: pipes are escaped for you and line breaks \
             become <br>. Untouched rows and text keep their exact bytes; aligned tables are re-padded. dryRun: true \
             checks and previews without writing. Pass a version from tables_list inside a table selector \
             ({"ref": "…", "version": "…"}) or as fileVersion to refuse the edit if the note changed since you read it.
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
             Example, a Notes column on every table that has a Name column and one note set by key: \
             [{"op":"add_column","tables":{"hasColumns":["Name"]},"name":"Notes"},{"op":"set_cells","table":"Leads", \
             "updates":[{"row":"Example Person","column":"Notes","value":"call back"}]}]. \(addressing)
             """, [
                "type": "object",
                "properties": [
                    "path": ["type": "string", "description": pathDescription],
                    "ops": ["type": "array", "items": ["type": "object", "properties": ["op": ["type": "string", "enum": MarkdownTables.operationNames]],
                                                        "required": ["op"]],
                            "description": "Operations, applied in order."],
                    "dryRun": ["type": "boolean", "description": "Check and preview without writing."],
                    "fileVersion": ["type": "string", "description": "The note's version from tables_list; the edit is refused if it changed."],
                    "actionName": ["type": "string", "description": "The Undo menu's name for the change."],
                ],
                "required": ["ops"],
                "additionalProperties": false,
            ] as [String: Any]),
        ]
    }

    private static let selectorSchemas: [[String: Any]] = [["type": "integer"], ["type": "string"], ["type": "object"], ["type": "array"]]

    static var mcpTools: [[String: Any]] {
        definitions.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] }
    }

    static var apiTools: [[String: Any]] {
        definitions.map { ["name": $0.name, "description": $0.description, "input_schema": $0.schema] }
    }

    /// How a call reads in the transcript while it runs; the result's summary replaces it.
    nonisolated static func label(tool: String, input: [String: Any]) -> String? {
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

    /// What the system prompt says about the tools.
    static func instructions(for backend: AgentBackend) -> String {
        guard AgentWindowTools.supports(backend) else {
            return "Catalog's table tools (tables_list, tables_read, tables_edit) are unavailable with this model; describe table changes for the user to make, or choose Claude or Codex in the model menu."
        }
        let prefix: String
        switch backend {
        case .claudeCode: prefix = "mcp__\(serverKey)__"
        default: prefix = ""
        }
        return """
        Markdown tables: Catalog gives you table tools (\(names.map { prefix + $0 }.joined(separator: ", "))). For ANY change to a \
        table in a note, use them; never retype a table with Edit/Write or rewrite it with a script. Start with tables_list \
        (handles, columns, key column; no need to read the whole note first, and tables_read finds a row's table), then make the whole change in one tables_edit call: address rows by key (e.g. the \
        Name cell), not by quoting them, and use one op with a bulk selector ("all", {"hasColumns": ["Name"]}, \
        {"under": "Heading"}) for a change across many tables. Edits to an open note land in its tab as one undo step. \
        CSV and TSV files are tables too: give their path; the file is one table (its first line the header, cells plain \
        text), edited with the same ops (set_cells by key, add/rename/delete/move/fill columns, add/delete/move rows, sort) \
        and written back with only the changed records rewritten, quoted as needed. Excel workbooks (.xlsx) are read-only: \
        tables_list and tables_read show each sheet as a table.
        """
    }

    // MARK: Calling

    static func call(_ name: String, _ input: [String: Any], target: NoteToolTarget) async -> NoteToolResult {
        let summary = label(tool: name, input: input) ?? name
        do {
            // CSV, TSV and Excel files have their own reader and writer.
            if names.contains(name), let url = try SpreadsheetTableTools.file(input, target: target) {
                return try SpreadsheetTableTools.call(name, input, url: url, target: target)
            }
            switch name {
            case "tables_list": return try list(input, target: target)
            case "tables_read": return try read(input, target: target)
            case "tables_edit": return try await edit(input, target: target)
            default: return NoteToolResult(text: "Unknown tool \(name); tools: \(names.joined(separator: ", "))", isError: true, summary: name)
            }
        } catch let failure as MarkdownTables.Failure {
            return NoteToolResult(text: failure.message, isError: true, summary: summary)
        } catch {
            return NoteToolResult(text: error.localizedDescription, isError: true, summary: summary)
        }
    }

    /// A note the tools act on: the open tab's buffer when it's open anywhere, else its file.
    struct Source {
        var url: URL?
        var display: String
        var doc: Document?
        var text: String
    }

    static let noteExtensions: Set<String> = ["md", "markdown", "mdown", "mkd", "txt", "text"]

    /// Resolves `path` inside the target's roots (symlinks resolved, no
    /// escaping with `..`), or the open note when it's omitted.
    static func source(_ input: [String: Any], target: NoteToolTarget) throws -> Source {
        let raw = (input["path"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        if raw.isEmpty {
            guard let doc = target.openNote else {
                throw MarkdownTables.Failure("No note is open in the user's tab; give \"path\".")
            }
            if let url = doc.url { return try source(for: url, target: target) }
            // An untitled note: only through its buffer.
            guard NoteTableHub.shared.host(of: doc) != nil else {
                throw MarkdownTables.Failure("The untitled note has been closed. Ask the user to reopen or save it.")
            }
            return Source(url: nil, display: "the untitled note “\(doc.displayTitle)”", doc: doc, text: doc.storage.string)
        }
        let expanded = (raw as NSString).expandingTildeInPath
        let base = target.roots.first ?? AgentSession.defaultDirectory
        let url = (expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : base.appendingPathComponent(expanded)).standardizedFileURL
        return try source(for: url, target: target)
    }

    static func source(for url: URL, target: NoteToolTarget) throws -> Source {
        try checkInside(url, roots: target.roots)
        let display = display(url, roots: target.roots)
        guard noteExtensions.contains(url.pathExtension.lowercased()) else {
            throw MarkdownTables.Failure("\(display) isn't a Markdown note (.md).")
        }
        if let live = NoteTableHub.shared.liveDocument(for: url) {
            live.host.prepareForAgentEdit(live.doc)
            return Source(url: url, display: display, doc: live.doc, text: live.doc.storage.string)
        }
        guard FileManager.default.fileExists(atPath: url.path) else { throw MarkdownTables.Failure("\(display) doesn't exist.") }
        return Source(url: url, display: display, doc: nil, text: try readFile(url, display: display))
    }

    /// Refuses a path outside every root, after resolving symlinks.
    static func checkInside(_ url: URL, roots: [URL]) throws {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        for root in roots {
            let base = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
            if resolved.count > base.count, resolved.starts(with: base) { return }
        }
        throw MarkdownTables.Failure("\(url.path) is outside the folders the tools may change (\(roots.map(\.path).joined(separator: ", "))).")
    }

    static func display(_ url: URL, roots: [URL]) -> String {
        let path = url.standardizedFileURL.path
        for root in roots {
            let base = root.standardizedFileURL.path
            if path.hasPrefix(base + "/") { return String(path.dropFirst(base.count + 1)) }
        }
        return path
    }

    static func readFile(_ url: URL, display: String) throws -> String {
        var result: Result<String, Error> = .failure(MarkdownTables.Failure("Couldn’t read \(display)."))
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            do {
                let data = try Data(contentsOf: readURL)
                guard let text = String(data: data, encoding: .utf8) else {
                    result = .failure(MarkdownTables.Failure("\(display) isn't UTF-8 text."))
                    return
                }
                result = .success(text)
            } catch {
                result = .failure(error)
            }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    // MARK: tables_list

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

    static func list(_ input: [String: Any], target: NoteToolTarget) throws -> NoteToolResult {
        let note = try source(input, target: target)
        let tables = MarkdownTables.parse(note.text)
        var selected = Array(tables.indices)
        if let selector = input["table"] { selected = try MarkdownTables.select(selector, in: tables, single: false) }
        var pairs: [(String, OrderedJSON?)] = [
            ("path", .string(note.display)),
            ("fileVersion", .string(MarkdownTables.fingerprint(note.text))),
            ("open", note.doc != nil ? .bool(true) : nil),
            ("count", .int(tables.count)),
            ("tables", .array(selected.map { tableSummary(tables[$0]) })),
        ]
        if input["rows"] as? Bool == true, selected.count == 1 {
            let table = tables[selected[0]]
            let limit = min(MarkdownTables.intValue(input["limit"]) ?? defaultRowLimit, maxRowLimit)
            pairs.append(("rows", rowsJSON(table, columns: Array(0..<table.columnCount), rows: Array(0..<min(table.bodyCount, limit)), plain: false)))
            if table.bodyCount > limit { pairs.append(("more", .string("\(table.bodyCount - limit) more rows: use tables_read with offset \(limit + 1)."))) }
        }
        return NoteToolResult(text: OrderedJSON.obj(pairs).text,
                              summary: "Listed \(tables.count) table\(tables.count == 1 ? "" : "s") in \((note.display as NSString).lastPathComponent)",
                              url: note.url)
    }

    static func rowsJSON(_ table: MarkdownTables.Table, columns: [Int], rows: [Int], plain: Bool) -> OrderedJSON {
        .array(rows.map { row in
            .array([.int(row + 1)] + columns.map { column in
                let value = table.value(row: row + 2, column: column)
                return .string(plain ? MarkdownTables.plainText(value) : value)
            })
        })
    }

    // MARK: tables_read

    static func read(_ input: [String: Any], target: NoteToolTarget) throws -> NoteToolResult {
        let note = try source(input, target: target)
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
        return NoteToolResult(text: json.text, summary: "Read \(shown.count) row\(shown.count == 1 ? "" : "s") of \(table.ref)", url: note.url)
    }

    // MARK: tables_edit

    static func edit(_ input: [String: Any], target: NoteToolTarget) async throws -> NoteToolResult {
        guard let ops = input["ops"] as? [[String: Any]] else {
            throw MarkdownTables.Failure("needs \"ops\": a list of operations such as {\"op\": \"add_column\", …}.")
        }
        let dryRun = input["dryRun"] as? Bool == true
        let note = try source(input, target: target)
        if let expected = input["fileVersion"] as? String, expected != MarkdownTables.fingerprint(note.text) {
            throw MarkdownTables.Failure("\(note.display) changed since you read it (fileVersion \(expected), now \(MarkdownTables.fingerprint(note.text))). Re-read it with tables_list and retry.")
        }
        let outcome = try MarkdownTables.apply(ops, to: note.text)
        let actionName = (input["actionName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? actionName(for: outcome)
        var written = false
        if !dryRun, outcome.changed {
            try write(outcome, to: note, actionName: actionName, target: target)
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
            ("openTab", note.doc != nil ? .string("applied to the open tab as one undo step (“Undo \(actionName)”)") : nil),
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
        return NoteToolResult(text: json.text, summary: summary, url: note.url)
    }

    /// The Undo menu's name: "Add Column", "Set Cells", or "Table Edit" for a mix.
    static func actionName(for outcome: MarkdownTables.EditOutcome) -> String {
        let ops = Set(outcome.operations.map(\.op))
        guard ops.count == 1, let op = ops.first else { return "Table Edit" }
        return op.split(separator: "_").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
    }

    /// Into the open tab (one undo step; the tab then saves), else the file, atomically.
    static func write(_ outcome: MarkdownTables.EditOutcome, to note: Source, actionName: String, target: NoteToolTarget) throws {
        if let doc = note.doc {
            guard let host = NoteTableHub.shared.host(of: doc) else { throw MarkdownTables.Failure("The tab showing \(note.display) has closed. Try again.") }
            guard doc.storage.string == note.text else { throw MarkdownTables.Failure("\(note.display) changed while the edit was being made. Re-read it and retry.") }
            guard host.applyAgentTableEdit(doc, edits: outcome.edits, actionName: actionName) else {
                throw MarkdownTables.Failure("The open tab couldn’t take the edit. Re-read \(note.display) and retry.")
            }
            return
        }
        guard let url = note.url else { throw MarkdownTables.Failure("The note has no file and isn't open.") }
        var failure: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinationError) { writeURL in
            do {
                // Refuse to overwrite a change made since the read.
                guard let current = String(data: try Data(contentsOf: writeURL), encoding: .utf8), current == note.text else {
                    failure = MarkdownTables.Failure("\(note.display) changed on disk while the edit was being made. Re-read it and retry.")
                    return
                }
                try Data(outcome.text.utf8).write(to: writeURL, options: .atomic)
            } catch {
                failure = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let failure { throw failure }
        NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: ["urls": [url]])
    }
}
