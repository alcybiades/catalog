import Foundation

/// Addressing and operations on a note's tables (see `MarkdownTables`).
///
/// Tables: a 1-based index (`3` or `"#3"`), a name from `<!-- table: name -->`,
/// or the headings above it (`"Western > Tier 1"`; a trailing part of the path
/// is enough when unique, `" #2"` picks among several tables in one section).
/// Bulk selectors pick many: `"all"`, `{"all": true}`, `{"hasColumns": ["Name"]}`,
/// `{"headers": [...]}` (exactly these, in order), `{"under": "Western"}`, or a
/// list of selectors; criteria in one object combine. A selector object may
/// carry `"version"` (from a read) so a write fails if the table changed since.
///
/// Columns: header text (ignoring case, Markdown and extra spaces) or a
/// 1-based index. Rows: a key (a string, matched against the key column's
/// plain text, or `{"key": …, "column": …}`), a 1-based body row index
/// (`3` or `{"index": 3}`), or a filter `{"where": {"column": …, "equals" |
/// "contains" | "empty": …}}`. The key column is the first column headed
/// Name, ID, Title or Key, else the first column. Ambiguity is an error that
/// lists the candidates; nothing is ever guessed.
extension MarkdownTables {

    /// The result of a batch of operations.
    struct EditOutcome {
        var text: String
        /// Minimal edits from the old text to `text` (UTF-16 ranges in the old text, ascending).
        var edits: [TextEdit]
        var operations: [OperationReport]
        /// Before/after lines of the first changes, for a short preview.
        var preview: [PreviewHunk]
        var tables: [Table]
        var summary: String { operations.map(\.summary).joined(separator: "; ") }
        var changed: Bool { !edits.isEmpty }
    }

    struct OperationReport {
        var op: String
        var summary: String
        var tables: [String]
        var rowsChanged = 0
        var cellsChanged = 0
        var notes: [String] = []
    }

    struct PreviewHunk {
        /// 1-based line in the new text.
        var line: Int
        var before: [String]
        var after: [String]
    }

    static let operationNames = ["add_column", "rename_column", "delete_column", "move_column", "set_cells", "add_rows",
                                 "delete_rows", "move_row", "sort", "set_alignment", "fill_column", "name_table", "create_table"]

    // MARK: - Applying

    /// Applies `operations` in order, all or nothing. Throws a `Failure`
    /// naming the operation (`ops[2] (add_column): …`) when one can't apply.
    static func apply(_ operations: [[String: Any]], to text: String) throws -> EditOutcome {
        guard !operations.isEmpty else { throw Failure("ops is empty: give at least one operation.") }
        var bench = Workbench(text: text)
        try checkVersions(operations, tables: bench.tables)
        var reports: [OperationReport] = []
        for (position, operation) in operations.enumerated() {
            let name = operation["op"] as? String ?? ""
            do {
                guard operationNames.contains(name) else {
                    throw Failure("unknown op \"\(name)\". Ops: \(operationNames.joined(separator: ", ")).")
                }
                reports.append(try bench.run(name, operation))
            } catch let failure as Failure {
                throw Failure("ops[\(position)] (\(name.isEmpty ? "no op" : name)): \(failure.message) Nothing was changed.")
            }
        }
        let newText = join(bench.lines)
        let diff = lineDiff(lines(of: text), bench.lines)
        return EditOutcome(text: newText, edits: diff.edits, operations: reports, preview: diff.preview, tables: bench.tables)
    }

    /// Versions given with table selectors must match the tables as they are now.
    private static func checkVersions(_ operations: [[String: Any]], tables: [Table]) throws {
        func visit(_ value: Any?) throws {
            if let object = value as? [String: Any] {
                if let version = object["version"] as? String {
                    var selector = object
                    selector["version"] = nil
                    let found = try select(selector.isEmpty ? "all" : selector, in: tables, single: false)
                    for index in found where tables[index].version != version {
                        throw Failure("Table \(tables[index].ref) changed since you read it (version \(version), now \(tables[index].version)). Re-read it with tables_list or tables_read and retry.")
                    }
                }
            } else if let list = value as? [Any] {
                for item in list { try visit(item) }
            }
        }
        for operation in operations {
            try visit(operation["table"])
            try visit(operation["tables"])
        }
    }

    /// The tables and lines being changed, reparsed after each operation.
    struct Workbench {
        var lines: [Line]
        var tables: [Table]
        let eol: String

        init(text: String) {
            lines = MarkdownTables.lines(of: text)
            tables = MarkdownTables.parse(lines)
            eol = MarkdownTables.dominantEOL(lines)
        }

        /// Writes changed tables back into the lines (their rows only).
        mutating func commit(_ changed: [(original: Table, updated: Table)]) {
            for (original, updated) in changed.sorted(by: { $0.original.startLine > $1.original.startLine }) {
                let tableEOL = original.eols.first { !$0.isEmpty } ?? eol
                let finalEOL = original.eols.last ?? eol
                var replacement: [Line] = []
                for (position, row) in updated.rows.enumerated() {
                    let last = position == updated.rows.count - 1
                    let own = position < updated.eols.count ? updated.eols[position] : ""
                    replacement.append(Line(text: row.rendered, eol: last ? finalEOL : (own.isEmpty ? tableEOL : own)))
                }
                lines.replaceSubrange(original.startLine..<original.endLine, with: replacement)
            }
            tables = MarkdownTables.parse(lines)
        }

        mutating func run(_ name: String, _ operation: [String: Any]) throws -> OperationReport {
            switch name {
            case "add_column": return try addColumn(operation)
            case "rename_column": return try renameColumn(operation)
            case "delete_column": return try deleteColumn(operation)
            case "move_column": return try moveColumn(operation)
            case "set_cells": return try setCells(operation)
            case "add_rows": return try addRows(operation)
            case "delete_rows": return try deleteRows(operation)
            case "move_row": return try moveRow(operation)
            case "sort": return try sort(operation)
            case "set_alignment": return try setAlignment(operation)
            case "fill_column": return try fillColumn(operation)
            case "name_table": return try nameTable(operation)
            case "create_table": return try createTable(operation)
            default: throw Failure("unknown op \"\(name)\".")
            }
        }

        // MARK: Selection

        private func targets(_ operation: [String: Any], single: Bool) throws -> [Int] {
            let selector = operation["tables"] ?? operation["table"]
            guard let selector, !(selector is NSNull) else {
                throw Failure(single ? "needs \"table\": an index, name or heading path (see tables_list)."
                                     : "needs \"tables\" (or \"table\"): \"all\", {\"hasColumns\": [\"Name\"]}, an index, name or heading path.")
            }
            return try MarkdownTables.select(selector, in: tables, single: single)
        }

        private func one(_ operation: [String: Any]) throws -> Int { try targets(operation, single: true)[0] }

        private func keyColumn(_ operation: [String: Any], table: Table) throws -> Int {
            guard let spec = operation["keyColumn"], !(spec is NSNull) else { return table.keyColumn }
            return try MarkdownTables.column(spec, in: table)
        }

        // MARK: Columns

        private mutating func addColumn(_ operation: [String: Any]) throws -> OperationReport {
            let name = try string(operation, "name")
            guard !name.contains("\n") else { throw Failure("a column name must be one line.") }
            let ifExists = operation["ifExists"] as? String ?? "error"
            guard ["error", "skip"].contains(ifExists) else { throw Failure("ifExists must be \"error\" or \"skip\".") }
            let selected = try targets(operation, single: false)
            let defaultValue = MarkdownTables.cellSource(try optionalString(operation, "default") ?? "")
            let values = operation["values"] as? [String: Any] ?? [:]
            if operation["values"] != nil && !(operation["values"] is [String: Any]) {
                throw Failure("values must be an object mapping row keys to cell values, e.g. {\"Example Name\": \"text\"}.")
            }
            let alignment = try optionalAlignment(operation)
            var changed: [(Table, Table)] = []
            var skipped: [String] = []
            var usedKeys = Set<String>()
            var cells = 0
            for index in selected {
                let original = tables[index]
                if original.headers.contains(where: { MarkdownTables.normalize($0) == MarkdownTables.normalize(name) }) {
                    if ifExists == "skip" { skipped.append(original.ref); continue }
                    throw Failure("table \(original.ref) already has a column \"\(name)\". Pass \"ifExists\": \"skip\" to leave tables that have it alone.")
                }
                let position = try insertPosition(operation, in: original, count: original.columnCount)
                let key = try keyColumn(operation, table: original)
                var bodyValues = [String](repeating: defaultValue, count: original.bodyCount)
                for (rowKey, value) in values {
                    let matches = MarkdownTables.rowsMatching(key: rowKey, column: key, in: original)
                    if matches.count > 1 {
                        throw Failure("\(matches.count) rows in \(original.ref) have \(original.headers[key]) \"\(rowKey)\" (rows \(matches.map { String($0 + 1) }.joined(separator: ", "))). Set those cells with set_cells by row index instead.")
                    }
                    if let row = matches.first {
                        bodyValues[row] = MarkdownTables.cellSource(MarkdownTables.stringValue(value))
                        usedKeys.insert(rowKey)
                    }
                }
                var table = original
                let aligned = MarkdownTables.isAligned(table)
                let pad = MarkdownTables.padding(table)
                for row in table.rows.indices {
                    let source: String
                    switch row {
                    case 0: source = MarkdownTables.cellSource(name)
                    case 1: source = MarkdownTables.delimiterText(alignment ?? .none)
                    default: source = bodyValues[row - 2]
                    }
                    insertSegment(&table.rows[row], source, at: position, pad: pad)
                }
                table.alignments.insert(alignment ?? .none, at: position)
                if aligned { MarkdownTables.realign(&table) }
                cells += table.rows.count - 1
                changed.append((original, table))
            }
            let unused = values.keys.filter { !usedKeys.contains($0) }.sorted()
            if !unused.isEmpty, !changed.isEmpty {
                let tableList = changed.map(\.0.ref).prefix(4).joined(separator: ", ")
                throw Failure("no row matches \(unused.map { "\"\($0)\"" }.joined(separator: ", ")) in the key column of \(tableList)\(changed.count > 4 ? "…" : ""). Check the spelling with tables_read, or name the key column with \"keyColumn\".")
            }
            if changed.isEmpty, !skipped.isEmpty {
                return OperationReport(op: "add_column", summary: "Column \(name) was already in \(MarkdownTables.tablesLabel(skipped))",
                                       tables: [], notes: ["skipped (already had \(name)): " + skipped.joined(separator: ", ")])
            }
            commit(changed)
            var report = OperationReport(op: "add_column", summary: "Added column \(name) to \(MarkdownTables.tablesLabel(changed.map(\.0.ref)))",
                                         tables: changed.map(\.0.ref), rowsChanged: changed.reduce(0) { $0 + $1.0.bodyCount }, cellsChanged: cells)
            if !skipped.isEmpty { report.notes.append("skipped (already had \(name)): " + skipped.joined(separator: ", ")) }
            return report
        }

        private mutating func renameColumn(_ operation: [String: Any]) throws -> OperationReport {
            let newName = try string(operation, "to")
            var changed: [(Table, Table)] = []
            for index in try targets(operation, single: false) {
                let original = tables[index]
                let column = try MarkdownTables.column(operation["column"], in: original)
                if original.headers.enumerated().contains(where: { $0.offset != column && MarkdownTables.normalize($0.element) == MarkdownTables.normalize(newName) }) {
                    throw Failure("table \(original.ref) already has a column \"\(newName)\".")
                }
                var table = original
                setSegment(&table, row: 0, column: column, MarkdownTables.cellSource(newName))
                changed.append((original, table))
            }
            let old = (operation["column"]).map(MarkdownTables.stringValue) ?? ""
            commit(changed)
            return OperationReport(op: "rename_column", summary: "Renamed column \(old) to \(newName) in \(MarkdownTables.tablesLabel(changed.map(\.0.ref)))",
                                   tables: changed.map(\.0.ref), cellsChanged: changed.count)
        }

        private mutating func deleteColumn(_ operation: [String: Any]) throws -> OperationReport {
            var changed: [(Table, Table)] = []
            var label = ""
            for index in try targets(operation, single: false) {
                let original = tables[index]
                let column = try MarkdownTables.column(operation["column"], in: original)
                guard original.columnCount > 1 else { throw Failure("\(original.ref) has only one column; a table needs at least one.") }
                label = original.headers[column]
                var table = original
                let aligned = MarkdownTables.isAligned(table)
                let pad = MarkdownTables.padding(table)
                for row in table.rows.indices where column < table.rows[row].segments.count {
                    table.rows[row].segments.remove(at: column)
                    if table.rows[row].segments.isEmpty { table.rows[row].segments = [""] }
                    MarkdownTables.normalizeEdges(&table.rows[row], pad: pad)
                }
                table.alignments.remove(at: column)
                if aligned { MarkdownTables.realign(&table) }
                changed.append((original, table))
            }
            commit(changed)
            return OperationReport(op: "delete_column", summary: "Deleted column \(label) from \(MarkdownTables.tablesLabel(changed.map(\.0.ref)))",
                                   tables: changed.map(\.0.ref), rowsChanged: changed.reduce(0) { $0 + $1.0.bodyCount })
        }

        private mutating func moveColumn(_ operation: [String: Any]) throws -> OperationReport {
            var changed: [(Table, Table)] = []
            var label = ""
            for index in try targets(operation, single: false) {
                let original = tables[index]
                let column = try MarkdownTables.column(operation["column"], in: original)
                label = original.headers[column]
                var table = original
                let aligned = MarkdownTables.isAligned(table)
                let pad = MarkdownTables.padding(table)
                // Positions count the other columns, as if this one were taken out first.
                var without = table
                for row in without.rows.indices where column < without.rows[row].segments.count { without.rows[row].segments.remove(at: column) }
                without.alignments.remove(at: column)
                let target = try insertPosition(operation, in: without, count: table.columnCount - 1, moving: column)
                guard target != column else { continue }
                for row in table.rows.indices {
                    while table.rows[row].segments.count < table.columnCount { table.rows[row].segments.append(MarkdownTables.segment("", pad: pad)) }
                    let segment = table.rows[row].segments.remove(at: column)
                    table.rows[row].segments.insert(segment, at: target)
                    MarkdownTables.normalizeEdges(&table.rows[row], pad: pad)
                }
                let alignment = table.alignments.remove(at: column)
                table.alignments.insert(alignment, at: target)
                if aligned { MarkdownTables.realign(&table) }
                changed.append((original, table))
            }
            commit(changed)
            return OperationReport(op: "move_column", summary: changed.isEmpty ? "Column \(label) was already in place" : "Moved column \(label) in \(MarkdownTables.tablesLabel(changed.map(\.0.ref)))",
                                   tables: changed.map(\.0.ref), rowsChanged: changed.reduce(0) { $0 + $1.0.bodyCount })
        }

        private mutating func setAlignment(_ operation: [String: Any]) throws -> OperationReport {
            guard let alignment = try optionalAlignment(operation) else { throw Failure("needs \"align\": left, center, right or none.") }
            var changed: [(Table, Table)] = []
            var label = ""
            for index in try targets(operation, single: false) {
                let original = tables[index]
                let column = try MarkdownTables.column(operation["column"], in: original)
                label = original.headers[column]
                guard original.alignments[column] != alignment else { continue }
                var table = original
                let aligned = MarkdownTables.isAligned(table)
                table.alignments[column] = alignment
                let width = max(table.rows[1].source(column).count, 3)
                setSegment(&table, row: 1, column: column, MarkdownTables.delimiterText(alignment, width: aligned ? width : 3))
                if aligned { MarkdownTables.realign(&table) }
                changed.append((original, table))
            }
            commit(changed)
            return OperationReport(op: "set_alignment", summary: changed.isEmpty ? "Column \(label) was already \(alignment.rawValue)-aligned"
                                       : "Aligned column \(label) \(alignment.rawValue) in \(MarkdownTables.tablesLabel(changed.map(\.0.ref)))",
                                   tables: changed.map(\.0.ref))
        }

        private mutating func fillColumn(_ operation: [String: Any]) throws -> OperationReport {
            let onlyEmpty = operation["onlyEmpty"] as? Bool ?? false
            let hasValue = operation["value"] != nil
            let copyFrom = operation["copyFrom"]
            let find = try optionalString(operation, "find")
            let modes = [hasValue, copyFrom != nil, find != nil].filter { $0 }.count
            guard modes == 1 else {
                throw Failure("give exactly one of \"value\" (a constant), \"copyFrom\" (another column) or \"find\" with \"replace\" (literal text).")
            }
            if find != nil, operation["replace"] == nil { throw Failure("\"find\" needs \"replace\" (use \"\" to remove).") }
            if let find, find.isEmpty { throw Failure("\"find\" can't be empty.") }
            var changed: [(Table, Table)] = []
            var cells = 0
            var label = ""
            for index in try targets(operation, single: false) {
                let original = tables[index]
                let column = try MarkdownTables.column(operation["column"], in: original)
                label = original.headers[column]
                let source = try copyFrom.map { try MarkdownTables.column($0, in: original) }
                var table = original
                var touched = false
                for row in 2..<table.rows.count {
                    let current = table.value(row: row, column: column)
                    if onlyEmpty && !current.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                    let updated: String
                    if hasValue {
                        updated = MarkdownTables.stringValue(operation["value"])
                    } else if let source {
                        updated = table.value(row: row, column: source)
                    } else {
                        updated = current.replacingOccurrences(of: find!, with: MarkdownTables.stringValue(operation["replace"]))
                    }
                    let encoded = MarkdownTables.cellSource(updated)
                    guard encoded != table.rows[row].source(column) else { continue }
                    setSegment(&table, row: row, column: column, encoded)
                    cells += 1
                    touched = true
                }
                if touched {
                    if MarkdownTables.isAligned(original) { MarkdownTables.realign(&table) }
                    changed.append((original, table))
                }
            }
            commit(changed)
            return OperationReport(op: "fill_column", summary: "Filled \(cells) cell\(cells == 1 ? "" : "s") of \(label) in \(MarkdownTables.tablesLabel(changed.map(\.0.ref)))",
                                   tables: changed.map(\.0.ref), rowsChanged: cells, cellsChanged: cells)
        }

        // MARK: Cells and rows

        private mutating func setCells(_ operation: [String: Any]) throws -> OperationReport {
            let index = try one(operation)
            let original = tables[index]
            var updates: [[String: Any]] = []
            if let list = operation["updates"] as? [[String: Any]] { updates = list }
            if operation["row"] != nil, let values = operation["values"] as? [String: Any] {
                updates.append(["row": operation["row"]!, "values": values])
            }
            guard !updates.isEmpty else {
                throw Failure("needs \"updates\": [{\"row\": <key or index>, \"column\": <header>, \"value\": <text>}] (or {\"row\": …, \"values\": {column: value}}).")
            }
            let key = try keyColumn(operation, table: original)
            var table = original
            var rowsTouched = Set<Int>()
            var cells = 0
            for (position, update) in updates.enumerated() {
                do {
                    guard let rowSpec = update["row"] else { throw Failure("needs \"row\".") }
                    let row = try MarkdownTables.rows(rowSpec, in: original, keyColumn: key, many: false)[0]
                    var pairs: [(Any?, Any?)] = []
                    if let values = update["values"] as? [String: Any] {
                        pairs = values.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
                    } else {
                        guard update["column"] != nil else { throw Failure("needs \"column\" and \"value\" (or \"values\").") }
                        guard update.keys.contains("value") else { throw Failure("needs \"value\" (use \"\" to clear the cell).") }
                        pairs = [(update["column"], update["value"])]
                    }
                    for (columnSpec, value) in pairs {
                        let column = try MarkdownTables.column(columnSpec, in: original)
                        let encoded = MarkdownTables.cellSource(MarkdownTables.stringValue(value))
                        guard encoded != table.rows[row + 2].source(column) else { continue }
                        setSegment(&table, row: row + 2, column: column, encoded)
                        rowsTouched.insert(row)
                        cells += 1
                    }
                } catch let failure as Failure {
                    throw Failure("updates[\(position)]: \(failure.message)")
                }
            }
            if cells > 0 {
                if MarkdownTables.isAligned(original) { MarkdownTables.realign(&table) }
                commit([(original, table)])
            }
            return OperationReport(op: "set_cells", summary: cells == 0 ? "\(original.ref) already had those values"
                                       : "Set \(cells) cell\(cells == 1 ? "" : "s") in \(original.ref)",
                                   tables: cells == 0 ? [] : [original.ref], rowsChanged: rowsTouched.count, cellsChanged: cells)
        }

        private mutating func addRows(_ operation: [String: Any]) throws -> OperationReport {
            let index = try one(operation)
            let original = tables[index]
            guard let rowsInput = operation["rows"] as? [Any], !rowsInput.isEmpty else {
                throw Failure("needs \"rows\": a list of objects ({column: value}) or arrays of values in column order.")
            }
            var table = original
            let pad = MarkdownTables.padding(table)
            var newRows: [Row] = []
            for (position, item) in rowsInput.enumerated() {
                var sources = [String](repeating: "", count: table.columnCount)
                if let object = item as? [String: Any] {
                    for (columnSpec, value) in object {
                        do { sources[try MarkdownTables.column(columnSpec, in: table)] = MarkdownTables.cellSource(MarkdownTables.stringValue(value)) }
                        catch let failure as Failure { throw Failure("rows[\(position)]: \(failure.message)") }
                    }
                } else if let list = item as? [Any] {
                    guard list.count <= table.columnCount else {
                        throw Failure("rows[\(position)] has \(list.count) values but \(table.ref) has \(table.columnCount) columns (\(table.headers.joined(separator: ", "))).")
                    }
                    for (column, value) in list.enumerated() { sources[column] = MarkdownTables.cellSource(MarkdownTables.stringValue(value)) }
                } else {
                    throw Failure("rows[\(position)] must be an object or an array.")
                }
                newRows.append(MarkdownTables.newRow(sources, like: table, pad: pad))
            }
            let at = try rowPosition(operation, in: table, defaultEnd: true)
            table.rows.insert(contentsOf: newRows, at: at + 2)
            table.eols.insert(contentsOf: Array(repeating: "", count: newRows.count), at: min(at + 2, table.eols.count))
            if MarkdownTables.isAligned(original) { MarkdownTables.realign(&table) }
            commit([(original, table)])
            return OperationReport(op: "add_rows", summary: "Added \(newRows.count) row\(newRows.count == 1 ? "" : "s") to \(original.ref)",
                                   tables: [original.ref], rowsChanged: newRows.count, cellsChanged: newRows.count * table.columnCount)
        }

        private mutating func deleteRows(_ operation: [String: Any]) throws -> OperationReport {
            let index = try one(operation)
            let original = tables[index]
            let key = try keyColumn(operation, table: original)
            var doomed = Set<Int>()
            if let list = operation["rows"] as? [Any] {
                for (position, spec) in list.enumerated() {
                    do { doomed.formUnion(try MarkdownTables.rows(spec, in: original, keyColumn: key, many: false)) }
                    catch let failure as Failure { throw Failure("rows[\(position)]: \(failure.message)") }
                }
            } else if let filter = operation["where"] {
                doomed.formUnion(try MarkdownTables.rows(["where": filter], in: original, keyColumn: key, many: true))
            } else if let spec = operation["row"] {
                doomed.formUnion(try MarkdownTables.rows(spec, in: original, keyColumn: key, many: false))
            } else {
                throw Failure("needs \"rows\" (keys or indexes) or \"where\" ({\"column\": …, \"equals\": …}).")
            }
            var table = original
            for row in doomed.sorted(by: >) {
                table.rows.remove(at: row + 2)
                if row + 2 < table.eols.count { table.eols.remove(at: row + 2) }
            }
            if MarkdownTables.isAligned(original) { MarkdownTables.realign(&table) }
            commit([(original, table)])
            return OperationReport(op: "delete_rows", summary: "Deleted \(doomed.count) row\(doomed.count == 1 ? "" : "s") from \(original.ref)",
                                   tables: [original.ref], rowsChanged: doomed.count)
        }

        private mutating func moveRow(_ operation: [String: Any]) throws -> OperationReport {
            let index = try one(operation)
            let original = tables[index]
            let key = try keyColumn(operation, table: original)
            guard let spec = operation["row"] else { throw Failure("needs \"row\" (a key or index).") }
            let row = try MarkdownTables.rows(spec, in: original, keyColumn: key, many: false)[0]
            var table = original
            let moving = table.rows.remove(at: row + 2)
            let eol = table.eols.remove(at: row + 2)
            let target = try rowPosition(operation, in: table, defaultEnd: false, original: original, moving: row)
            table.rows.insert(moving, at: target + 2)
            table.eols.insert(eol, at: target + 2)
            guard target != row else {
                return OperationReport(op: "move_row", summary: "Row \(original.value(row: row + 2, column: key)) was already there", tables: [])
            }
            commit([(original, table)])
            return OperationReport(op: "move_row", summary: "Moved row \(MarkdownTables.plainText(original.value(row: row + 2, column: key))) in \(original.ref)",
                                   tables: [original.ref], rowsChanged: 1)
        }

        private mutating func sort(_ operation: [String: Any]) throws -> OperationReport {
            var keys: [[String: Any]] = []
            if let list = operation["by"] as? [[String: Any]] { keys = list }
            else if let single = operation["by"] as? [String: Any] { keys = [single] }
            else if let column = operation["by"] as? String { keys = [["column": column]] }
            else if let column = operation["column"] { keys = [["column": column, "direction": operation["direction"] ?? "asc"]] }
            guard !keys.isEmpty else { throw Failure("needs \"by\": [{\"column\": …, \"direction\": \"asc\"|\"desc\", \"type\": \"auto\"|\"text\"|\"number\"|\"date\"|\"natural\"}].") }
            var changed: [(Table, Table)] = []
            var labels: [String] = []
            for index in try targets(operation, single: false) {
                let original = tables[index]
                var comparators: [(column: Int, descending: Bool, type: SortType)] = []
                labels = []
                for key in keys {
                    let column = try MarkdownTables.column(key["column"], in: original)
                    let direction = (key["direction"] as? String ?? "asc").lowercased()
                    guard ["asc", "desc", "ascending", "descending"].contains(direction) else { throw Failure("direction must be \"asc\" or \"desc\".") }
                    let typeName = (key["type"] as? String ?? "auto").lowercased()
                    guard let requested = SortType(rawValue: typeName) else { throw Failure("type must be auto, text, natural, number or date.") }
                    let values = (2..<original.rows.count).map { MarkdownTables.plainText(original.value(row: $0, column: column)) }
                    let type = try requested.resolved(for: values, column: original.headers[column])
                    comparators.append((column, direction.hasPrefix("desc"), type))
                    labels.append(original.headers[column] + (direction.hasPrefix("desc") ? " (descending)" : ""))
                }
                var table = original
                let body = Array(zip(table.rows.dropFirst(2), table.eols.dropFirst(2))).enumerated().map { ($0.offset, $0.element.0, $0.element.1) }
                let keyed = body.map { item -> (Int, Row, String, [SortKey]) in
                    (item.0, item.1, item.2, comparators.map { SortKey(text: MarkdownTables.plainText(MarkdownTables.unescape(item.1.source($0.column))), type: $0.type) })
                }
                let sorted = keyed.sorted { a, b in
                    for (position, comparator) in comparators.enumerated() {
                        let order = SortKey.compare(a.3[position], b.3[position], descending: comparator.descending)
                        if order != .orderedSame { return order == .orderedAscending }
                    }
                    return a.0 < b.0
                }
                guard sorted.map(\.0) != keyed.map(\.0) else { continue }
                table.rows = Array(table.rows.prefix(2)) + sorted.map(\.1)
                table.eols = Array(table.eols.prefix(2)) + sorted.map(\.2)
                changed.append((original, table))
            }
            commit(changed)
            let by = labels.joined(separator: ", then ")
            return OperationReport(op: "sort", summary: changed.isEmpty ? "Already sorted by \(by)" : "Sorted \(MarkdownTables.tablesLabel(changed.map(\.0.ref))) by \(by)",
                                   tables: changed.map(\.0.ref), rowsChanged: changed.reduce(0) { $0 + $1.0.bodyCount })
        }

        // MARK: Whole tables

        private mutating func nameTable(_ operation: [String: Any]) throws -> OperationReport {
            let index = try one(operation)
            let table = tables[index]
            let name = try string(operation, "name").trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains("-->"), !name.contains("\n"), !name.hasPrefix("#") else {
                throw Failure("a table name must be one line, not start with \"#\", and not contain \"-->\".")
            }
            if let other = tables.first(where: { $0.index != table.index && $0.name.map(MarkdownTables.normalize) == MarkdownTables.normalize(name) }) {
                throw Failure("table \(other.ref) (#\(other.index)) already has that name.")
            }
            let quote = String(repeating: "> ", count: table.quoteDepth)
            let header = table.rows[0].prefix
            let indent = String(header.dropFirst(MarkdownTables.quoteMarkers(header).length).prefix { $0 == " " || $0 == "\t" })
            let comment = Line(text: quote + indent + "<!-- table: \(name) -->", eol: lines[table.startLine].eol.isEmpty ? eol : lines[table.startLine].eol)
            if let line = table.nameLine {
                lines[line].text = comment.text
            } else {
                lines.insert(comment, at: table.startLine)
            }
            let old = table.ref
            tables = MarkdownTables.parse(lines)
            return OperationReport(op: "name_table", summary: "Named table \(old) “\(name)”", tables: [name])
        }

        private mutating func createTable(_ operation: [String: Any]) throws -> OperationReport {
            guard let headerValues = operation["headers"] as? [Any], !headerValues.isEmpty else {
                throw Failure("needs \"headers\": the column names.")
            }
            let headers = headerValues.map { MarkdownTables.cellSource(MarkdownTables.stringValue($0)) }
            var alignments = [Alignment](repeating: .none, count: headers.count)
            if let given = operation["alignments"] as? [String] {
                for (column, name) in given.prefix(headers.count).enumerated() {
                    guard let alignment = Alignment(rawValue: name.lowercased()) else { throw Failure("alignments must be left, center, right or none.") }
                    alignments[column] = alignment
                }
            }
            var body: [[String]] = []
            for (position, item) in (operation["rows"] as? [Any] ?? []).enumerated() {
                var sources = [String](repeating: "", count: headers.count)
                if let list = item as? [Any] {
                    guard list.count <= headers.count else { throw Failure("rows[\(position)] has more values than there are headers.") }
                    for (column, value) in list.enumerated() { sources[column] = MarkdownTables.cellSource(MarkdownTables.stringValue(value)) }
                } else if let object = item as? [String: Any] {
                    for (name, value) in object {
                        guard let column = headers.firstIndex(where: { MarkdownTables.normalize($0) == MarkdownTables.normalize(name) }) else {
                            throw Failure("rows[\(position)] names a column \"\(name)\" that isn't in headers.")
                        }
                        sources[column] = MarkdownTables.cellSource(MarkdownTables.stringValue(value))
                    }
                } else {
                    throw Failure("rows[\(position)] must be an object or an array.")
                }
                body.append(sources)
            }
            let name = try optionalString(operation, "name")
            if let name, tables.contains(where: { $0.name.map(MarkdownTables.normalize) == MarkdownTables.normalize(name) }) {
                throw Failure("another table is already named \"\(name)\".")
            }
            // Where: under a heading (end of its section), after a table, at a line, or the end.
            var at = lines.count
            if let heading = operation["under"] as? String {
                at = try sectionEnd(heading)
            } else if let after = operation["afterTable"] {
                let found = try MarkdownTables.select(after, in: tables, single: true)[0]
                at = tables[found].endLine
            } else if let line = MarkdownTables.intValue(operation["atLine"]) {
                guard line >= 1, line <= lines.count + 1 else { throw Failure("atLine must be between 1 and \(lines.count + 1).") }
                at = line - 1
            }
            var rows = [Row(prefix: "", leadingPipe: true, segments: headers, trailingPipe: true, suffix: ""),
                        Row(prefix: "", leadingPipe: true, segments: alignments.map { MarkdownTables.delimiterText($0) }, trailingPipe: true, suffix: "")]
            rows += body.map { Row(prefix: "", leadingPipe: true, segments: $0, trailingPipe: true, suffix: "") }
            var table = Table(index: 0, startLine: 0, rows: rows, eols: [], alignments: alignments, quoteDepth: 0, name: nil, nameLine: nil, headingPath: [])
            MarkdownTables.realign(&table)
            var block: [Line] = []
            if let name { block.append(Line(text: "<!-- table: \(name) -->", eol: eol)) }
            block += table.rows.map { Line(text: $0.rendered, eol: eol) }
            // Blank lines around it, without doubling ones already there.
            if at > 0, !lines[at - 1].text.trimmingCharacters(in: .whitespaces).isEmpty { block.insert(Line(text: "", eol: eol), at: 0) }
            if at < lines.count, !lines[at].text.trimmingCharacters(in: .whitespaces).isEmpty { block.append(Line(text: "", eol: eol)) }
            if at == lines.count, let last = block.indices.last { block[last].eol = lines.last.map { $0.eol.isEmpty ? "" : eol } ?? eol }
            if at > 0, lines[at - 1].eol.isEmpty { lines[at - 1].eol = eol }
            lines.insert(contentsOf: block, at: at)
            tables = MarkdownTables.parse(lines)
            let created = tables.first { $0.startLine >= at && $0.startLine <= at + 3 }
            return OperationReport(op: "create_table", summary: "Created table \(created?.ref ?? (name ?? "")) (\(body.count) row\(body.count == 1 ? "" : "s"))",
                                   tables: created.map { [$0.ref] } ?? [], rowsChanged: body.count, cellsChanged: body.count * headers.count)
        }

        /// The line where a heading's section ends (before the next heading of the same or a higher level).
        private func sectionEnd(_ heading: String) throws -> Int {
            let wanted = heading.components(separatedBy: ">").map { MarkdownTables.normalize($0) }.filter { !$0.isEmpty }
            var path: [(level: Int, text: String)] = []
            var start: (line: Int, level: Int)?
            var candidates: [String] = []
            var fence = false
            for (index, line) in lines.enumerated() {
                let text = line.text
                if text.range(of: #"^[ \t]{0,3}(```|~~~)"#, options: .regularExpression) != nil { fence.toggle(); continue }
                guard !fence, let match = text.range(of: #"^[ \t]{0,3}#{1,6}([ \t]|$)"#, options: .regularExpression) else { continue }
                let level = text[match].filter { $0 == "#" }.count
                let title = MarkdownTables.plainText(String(text[match.upperBound...]).replacingOccurrences(of: #"[ \t]+#+[ \t]*$"#, with: "", options: .regularExpression))
                if let open = start, level <= open.level { return index }
                path.removeAll { $0.level >= level }
                path.append((level, title))
                candidates.append(path.map(\.text).joined(separator: " > "))
                let normalized = path.map { MarkdownTables.normalize($0.text) }
                if start == nil, normalized.count >= wanted.count, Array(normalized.suffix(wanted.count)) == wanted { start = (index, level) }
            }
            if start != nil { return lines.count }
            throw Failure("no heading \"\(heading)\". Headings: \(candidates.prefix(30).joined(separator: "; ")).")
        }

        // MARK: Helpers

        private func string(_ operation: [String: Any], _ key: String) throws -> String {
            guard let value = operation[key], !(value is NSNull) else { throw Failure("needs \"\(key)\".") }
            let text = MarkdownTables.stringValue(value)
            guard !text.trimmingCharacters(in: .whitespaces).isEmpty else { throw Failure("\"\(key)\" can't be empty.") }
            return text
        }

        private func optionalString(_ operation: [String: Any], _ key: String) throws -> String? {
            guard let value = operation[key], !(value is NSNull) else { return nil }
            return MarkdownTables.stringValue(value)
        }

        private func optionalAlignment(_ operation: [String: Any]) throws -> Alignment? {
            guard let name = operation["align"] as? String else { return nil }
            guard let alignment = Alignment(rawValue: name.lowercased()) else { throw Failure("align must be left, center, right or none.") }
            return alignment
        }

        /// Where a column goes: `position` (1-based), `after` / `before` a column, else the end.
        private func insertPosition(_ operation: [String: Any], in table: Table, count: Int, moving: Int? = nil) throws -> Int {
            if let after = operation["after"] {
                return try MarkdownTables.column(after, in: table) + 1
            }
            if let before = operation["before"] {
                return try MarkdownTables.column(before, in: table)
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

        /// Where rows go (0-based among body rows): `position` (1-based,
        /// "start", "end"), `after` / `before` a row; default the end.
        private func rowPosition(_ operation: [String: Any], in table: Table, defaultEnd: Bool,
                                 original: Table? = nil, moving: Int? = nil) throws -> Int {
            let lookup = original ?? table
            let key = try keyColumn(operation, table: lookup)
            func adjusted(_ row: Int) -> Int { moving.map { row > $0 ? row - 1 : row } ?? row }
            if let after = operation["after"] {
                let row = try MarkdownTables.rows(after, in: lookup, keyColumn: key, many: false)[0]
                if row == moving { throw Failure("a row can't move after itself.") }
                return adjusted(row) + 1
            }
            if let before = operation["before"] {
                let row = try MarkdownTables.rows(before, in: lookup, keyColumn: key, many: false)[0]
                if row == moving { throw Failure("a row can't move before itself.") }
                return adjusted(row)
            }
            if let position = MarkdownTables.intValue(operation["position"]) {
                guard position >= 1, position <= table.bodyCount + 1 else { throw Failure("position must be between 1 and \(table.bodyCount + 1).") }
                return position - 1
            }
            if let text = operation["position"] as? String {
                switch text.lowercased() {
                case "start", "first", "top": return 0
                case "end", "last", "bottom": return table.bodyCount
                default: throw Failure("position must be a 1-based row number, \"start\" or \"end\".")
                }
            }
            guard defaultEnd else { throw Failure("needs where to move it: \"after\" or \"before\" a row, or \"position\".") }
            return table.bodyCount
        }

        private func insertSegment(_ row: inout Row, _ source: String, at position: Int, pad tablePad: Int) {
            let pad = MarkdownTables.padding(row, default: tablePad)
            while row.segments.count < position { row.segments.append(MarkdownTables.segment("", pad: pad)) }
            row.segments.insert(MarkdownTables.segment(source, pad: pad), at: position)
            MarkdownTables.normalizeEdges(&row, pad: pad)
        }

        private func setSegment(_ table: inout Table, row: Int, column: Int, _ source: String) {
            let pad = MarkdownTables.padding(table.rows[row], default: MarkdownTables.padding(table))
            while table.rows[row].segments.count <= column { table.rows[row].segments.append(MarkdownTables.segment("", pad: pad)) }
            table.rows[row].segments[column] = MarkdownTables.segment(source, pad: pad)
            MarkdownTables.normalizeEdges(&table.rows[row], pad: pad)
        }
    }

    // MARK: - Addressing

    /// Positions in `tables` that `selector` picks. `single`: exactly one, or an error.
    static func select(_ selector: Any, in tables: [Table], single: Bool) throws -> [Int] {
        var found: [Int] = []
        func add(_ positions: [Int]) { for position in positions where !found.contains(position) { found.append(position) } }
        if let list = selector as? [Any] {
            for item in list { add(try select(item, in: tables, single: true)) }
        } else if let object = selector as? [String: Any] {
            add(try selectObject(object, in: tables))
        } else if let text = selector as? String, ["all", "*", "every"].contains(text.lowercased().trimmingCharacters(in: .whitespaces)) {
            add(Array(tables.indices))
        } else {
            add(try selectOne(selector, in: tables))
        }
        guard !found.isEmpty else {
            throw Failure("no table matches \(describe(selector)). Tables: \(catalog(tables)).")
        }
        if single, found.count > 1 {
            throw Failure("\(describe(selector)) matches \(found.count) tables: \(found.prefix(12).map { "#\(tables[$0].index) \(tables[$0].ref)" }.joined(separator: "; ")). Pick one (by index \"#n\", or a fuller heading path).")
        }
        return found.sorted()
    }

    private static func selectObject(_ object: [String: Any], in tables: [Table]) throws -> [Int] {
        var candidates = Array(tables.indices)
        var used = false
        if let index = object["index"] { used = true; candidates = candidates.filter { try! selectOne(index, in: tables, allowMissing: true).contains($0) } }
        if let ref = object["ref"] ?? object["name"] ?? object["heading"] {
            used = true
            let matches = try selectOne(ref, in: tables)
            candidates = candidates.filter(matches.contains)
        }
        if let list = object["tables"] as? [Any] {
            used = true
            let matches = try select(list, in: tables, single: false)
            candidates = candidates.filter(matches.contains)
        }
        if object["all"] as? Bool == true { used = true }
        var columns: [String] = []
        if let list = object["hasColumns"] as? [Any] { columns = list.map(stringValue) }
        if let one = object["hasColumn"] { columns.append(stringValue(one)) }
        if !columns.isEmpty {
            used = true
            let wanted = columns.map(normalize)
            candidates = candidates.filter { position in
                let headers = Set(tables[position].headers.map(normalize))
                return wanted.allSatisfy(headers.contains)
            }
        }
        if let list = object["headers"] as? [Any] {
            used = true
            let wanted = list.map { normalize(stringValue($0)) }
            candidates = candidates.filter { tables[$0].headers.map(normalize) == wanted }
        }
        if let under = object["under"] {
            used = true
            let wanted = stringValue(under).components(separatedBy: ">").map(normalize).filter { !$0.isEmpty }
            candidates = candidates.filter { position in
                let path = tables[position].headingPath.map(normalize)
                guard wanted.count <= path.count, !wanted.isEmpty else { return false }
                // The headings appear in order along the path.
                for start in 0...(path.count - wanted.count) where Array(path[start..<(start + wanted.count)]) == wanted { return true }
                return false
            }
        }
        guard used else {
            throw Failure("a table selector object needs one of: index, ref/name/heading, all, hasColumns, headers, under, tables.")
        }
        return candidates
    }

    /// One table by index, name or heading path (the ones it names; the caller checks how many).
    private static func selectOne(_ selector: Any, in tables: [Table], allowMissing: Bool = false) throws -> [Int] {
        if let number = intValue(selector) {
            guard let position = tables.firstIndex(where: { $0.index == number }) else {
                if allowMissing { return [] }
                throw Failure("there is no table #\(number); this note has \(tables.count) table\(tables.count == 1 ? "" : "s").")
            }
            return [position]
        }
        guard var text = selector as? String else { throw Failure("a table selector must be an index, a name, a heading path, \"all\" or an object.") }
        text = text.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("#"), let number = Int(text.dropFirst()) { return try selectOne(number, in: tables, allowMissing: allowMissing) }
        let normalized = normalize(text)
        let named = tables.indices.filter { tables[$0].name.map(normalize) == normalized }
        if !named.isEmpty { return named }
        // A heading path, with an optional " #n" for the nth table in that section.
        var ordinal: Int?
        var pathText = text
        if let match = text.range(of: #"\s*#(\d+)$"#, options: .regularExpression) {
            ordinal = Int(text[match].filter(\.isNumber))
            pathText = String(text[..<match.lowerBound])
        }
        let wanted = pathText.components(separatedBy: ">").map(normalize).filter { !$0.isEmpty }
        guard !wanted.isEmpty else { return [] }
        let exact = tables.indices.filter { tables[$0].headingPath.map(normalize) == wanted }
        var matches = exact.isEmpty ? tables.indices.filter { position in
            let path = tables[position].headingPath.map(normalize)
            return path.count >= wanted.count && Array(path.suffix(wanted.count)) == wanted
        } : exact
        if let ordinal { matches = matches.filter { tables[$0].sectionOrdinal == ordinal } }
        return matches
    }

    /// The tables, for an error message.
    static func catalog(_ tables: [Table]) -> String {
        if tables.isEmpty { return "(this note has no tables)" }
        let listed = tables.prefix(25).map { "#\($0.index) \($0.ref) [\($0.headers.joined(separator: ", "))]" }
        return listed.joined(separator: "; ") + (tables.count > 25 ? "; … \(tables.count - 25) more" : "")
    }

    static func describe(_ selector: Any) -> String {
        if let data = try? JSONSerialization.data(withJSONObject: selector, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) {
            return String(decoding: data, as: UTF8.self)
        }
        return "\(selector)"
    }

    static func tablesLabel(_ refs: [String]) -> String {
        refs.count == 1 ? refs[0] : "\(refs.count) tables"
    }

    /// A column (0-based) by header text or 1-based index.
    static func column(_ spec: Any?, in table: Table) throws -> Int {
        guard let spec, !(spec is NSNull) else { throw Failure("needs \"column\" (a header or 1-based index). \(table.ref) has: \(table.headers.joined(separator: ", ")).") }
        if let number = spec as? NSNumber, !isBool(number) {
            let index = number.intValue
            guard index >= 1, index <= table.columnCount else {
                throw Failure("column \(index) is out of range; \(table.ref) has \(table.columnCount) columns (\(table.headers.joined(separator: ", "))).")
            }
            return index - 1
        }
        guard let text = spec as? String else { throw Failure("a column must be a header or a 1-based index.") }
        let wanted = normalize(text)
        let matches = table.headers.indices.filter { normalize(table.headers[$0]) == wanted }
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            throw Failure("\(table.ref) has \(matches.count) columns headed \"\(text)\" (columns \(matches.map { String($0 + 1) }.joined(separator: ", "))); use the column number.")
        }
        if let number = Int(text), number >= 1, number <= table.columnCount { return number - 1 }
        throw Failure("\(table.ref) has no column \"\(text)\". Columns: \(table.headers.enumerated().map { "\($0.offset + 1) \($0.element)" }.joined(separator: ", ")).")
    }

    /// Body rows (0-based) whose `column` cell reads `key` (plain text,
    /// ignoring case and Markdown; or the exact cell source).
    static func rowsMatching(key: String, column: Int, in table: Table) -> [Int] {
        let wanted = normalize(key)
        let raw = key.trimmingCharacters(in: .whitespaces)
        return (0..<table.bodyCount).filter { row in
            let value = table.value(row: row + 2, column: column)
            return normalize(value) == wanted || value == raw
        }
    }

    /// Body rows (0-based) a row spec picks.
    static func rows(_ spec: Any, in table: Table, keyColumn: Int, many: Bool) throws -> [Int] {
        if let number = spec as? NSNumber, !isBool(number) {
            return [try rowIndex(number.intValue, in: table)]
        }
        if let key = spec as? String {
            return [try uniqueRow(key: key, column: keyColumn, in: table)]
        }
        guard let object = spec as? [String: Any] else { throw Failure("a row is a key (string), a 1-based index, or {\"key\"|\"index\"|\"where\": …}.") }
        if let index = intValue(object["index"]) { return [try rowIndex(index, in: table)] }
        if let key = object["key"] {
            let keyed = try object["column"].map { try MarkdownTables.column($0, in: table) } ?? keyColumn
            return [try uniqueRow(key: stringValue(key), column: keyed, in: table)]
        }
        let filter = object["where"] as? [String: Any] ?? object
        guard filter["column"] != nil else { throw Failure("a row filter needs \"column\" and one of \"equals\", \"contains\", \"empty\".") }
        let column = try column(filter["column"], in: table)
        let matches: [Int]
        if let equals = filter["equals"] {
            matches = rowsMatching(key: stringValue(equals), column: column, in: table)
        } else if let contains = filter["contains"] {
            let wanted = normalize(stringValue(contains))
            matches = (0..<table.bodyCount).filter { normalize(table.value(row: $0 + 2, column: column)).contains(wanted) }
        } else if let empty = filter["empty"] as? Bool {
            matches = (0..<table.bodyCount).filter { plainText(table.value(row: $0 + 2, column: column)).isEmpty == empty }
        } else {
            throw Failure("a row filter needs one of \"equals\", \"contains\", \"empty\".")
        }
        guard !matches.isEmpty else { throw Failure("no row in \(table.ref) matches \(describe(filter)).") }
        if !many, matches.count > 1 {
            throw Failure("\(matches.count) rows in \(table.ref) match \(describe(filter)) (rows \(matches.prefix(20).map { String($0 + 1) }.joined(separator: ", "))); pick one by index.")
        }
        return matches
    }

    private static func rowIndex(_ index: Int, in table: Table) throws -> Int {
        guard index >= 1, index <= table.bodyCount else {
            throw Failure("row \(index) is out of range; \(table.ref) has \(table.bodyCount) body row\(table.bodyCount == 1 ? "" : "s") (1-based).")
        }
        return index - 1
    }

    private static func uniqueRow(key: String, column: Int, in table: Table) throws -> Int {
        let matches = rowsMatching(key: key, column: column, in: table)
        let header = table.headers[column]
        if matches.count == 1 { return matches[0] }
        if matches.count > 1 {
            throw Failure("\(matches.count) rows in \(table.ref) have \(header) \"\(key)\" (rows \(matches.map { String($0 + 1) }.joined(separator: ", "))). Use {\"index\": n} or {\"key\": …, \"column\": <another column>}.")
        }
        let wanted = normalize(key)
        let near = (0..<table.bodyCount).map { plainText(table.value(row: $0 + 2, column: column)) }
            .filter { !wanted.isEmpty && ($0.lowercased().contains(wanted) || wanted.contains($0.lowercased()) && !$0.isEmpty) }
        let all = (0..<min(table.bodyCount, 12)).map { plainText(table.value(row: $0 + 2, column: column)) }
        throw Failure("no row in \(table.ref) has \(header) \"\(key)\"" + (near.isEmpty
            ? ". \(header) values: \(all.map { "\"\($0)\"" }.joined(separator: ", "))\(table.bodyCount > 12 ? ", …" : "")."
            : ". Did you mean \(near.prefix(5).map { "\"\($0)\"" }.joined(separator: ", "))?"))
    }

    // MARK: - Values

    static func isBool(_ number: NSNumber) -> Bool { CFGetTypeID(number) == CFBooleanGetTypeID() }

    static func intValue(_ value: Any?) -> Int? {
        if let number = value as? NSNumber, !isBool(number) { return number.intValue }
        if let text = value as? String, let number = Int(text.trimmingCharacters(in: .whitespaces)) { return number }
        return nil
    }

    /// Any JSON value as cell text (null as empty).
    static func stringValue(_ value: Any?) -> String {
        switch value {
        case nil, is NSNull: return ""
        case let text as String: return text
        case let number as NSNumber:
            if isBool(number) { return number.boolValue ? "true" : "false" }
            return number.stringValue
        default: return "\(value!)"
        }
    }

    // MARK: - Sorting

    enum SortType: String {
        case auto, text, natural, number, date

        func resolved(for values: [String], column: String) throws -> SortType {
            let filled = values.filter { !$0.isEmpty }
            switch self {
            case .auto:
                if !filled.isEmpty, filled.allSatisfy({ SortKey.number($0) != nil }) { return .number }
                if !filled.isEmpty, filled.allSatisfy({ SortKey.date($0) != nil }) { return .date }
                return .natural
            case .number:
                if let bad = filled.first(where: { SortKey.number($0) == nil }) {
                    throw Failure("\(column) has a value that isn't a number (\"\(bad)\"); sort it as text, or leave type as auto.")
                }
                return self
            case .date:
                if let bad = filled.first(where: { SortKey.date($0) == nil }) {
                    throw Failure("\(column) has a value that isn't a date I can read (\"\(bad)\"); dates like 2025-01-31, Jan 31 2025 or 31 January 2025 work.")
                }
                return self
            default:
                return self
            }
        }
    }

    struct SortKey {
        var text: String
        var type: SortType

        /// Empty cells go last whichever way the sort runs.
        static func compare(_ a: SortKey, _ b: SortKey, descending: Bool) -> ComparisonResult {
            if a.text.isEmpty || b.text.isEmpty {
                if a.text.isEmpty && b.text.isEmpty { return .orderedSame }
                return a.text.isEmpty ? .orderedDescending : .orderedAscending
            }
            var order: ComparisonResult
            switch a.type {
            case .number:
                let x = number(a.text) ?? 0, y = number(b.text) ?? 0
                order = x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
            case .date:
                let x = date(a.text) ?? .distantPast, y = date(b.text) ?? .distantPast
                order = x < y ? .orderedAscending : x > y ? .orderedDescending : .orderedSame
            case .text:
                order = a.text.compare(b.text, options: [.caseInsensitive])
            default:
                order = a.text.localizedStandardCompare(b.text)
            }
            if descending, order != .orderedSame { order = order == .orderedAscending ? .orderedDescending : .orderedAscending }
            return order
        }

        static func number(_ text: String) -> Double? {
            var cleaned = text.replacingOccurrences(of: #"[,\s$€£¥%]"#, with: "", options: .regularExpression)
            if cleaned.hasPrefix("(") && cleaned.hasSuffix(")") { cleaned = "-" + cleaned.dropFirst().dropLast() }
            cleaned = cleaned.replacingOccurrences(of: "−", with: "-")
            guard !cleaned.isEmpty else { return nil }
            return Double(cleaned)
        }

        private static let formats = ["yyyy-MM-dd", "yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm:ss", "yyyy/MM/dd", "yyyy-MM", "MMM d, yyyy",
                                      "MMMM d, yyyy", "MMM d yyyy", "MMMM d yyyy", "d MMM yyyy", "d MMMM yyyy", "MM/dd/yyyy",
                                      "M/d/yyyy", "MMM yyyy", "MMMM yyyy", "yyyy"]
        nonisolated(unsafe) private static let formatters: [DateFormatter] = formats.map { format in
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(identifier: "UTC")
            formatter.dateFormat = format
            formatter.isLenient = false
            return formatter
        }

        static func date(_ text: String) -> Date? {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            for formatter in formatters {
                if let date = formatter.date(from: trimmed) { return date }
            }
            return nil
        }
    }

    // MARK: - Diff

    /// Line-level hunks between two versions, as minimal text edits (each
    /// trimmed to the characters that differ) and a short preview.
    static func lineDiff(_ old: [Line], _ new: [Line]) -> (edits: [TextEdit], preview: [PreviewHunk]) {
        var prefix = 0
        while prefix < old.count, prefix < new.count, old[prefix] == new[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < old.count - prefix, suffix < new.count - prefix, old[old.count - 1 - suffix] == new[new.count - 1 - suffix] { suffix += 1 }
        let a = Array(old[prefix..<(old.count - suffix)]), b = Array(new[prefix..<(new.count - suffix)])
        var hunks: [(old: Range<Int>, new: Range<Int>)] = []
        if a.isEmpty && b.isEmpty {
            hunks = []
        } else if a.isEmpty || b.isEmpty || a.count * b.count > 4_000_000 {
            hunks = [(prefix..<(prefix + a.count), prefix..<(prefix + b.count))]
        } else {
            // LCS over lines.
            let n = a.count, m = b.count
            var table = [Int32](repeating: 0, count: (n + 1) * (m + 1))
            for i in stride(from: n - 1, through: 0, by: -1) {
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[i * (m + 1) + j] = a[i] == b[j] ? table[(i + 1) * (m + 1) + j + 1] + 1
                        : max(table[(i + 1) * (m + 1) + j], table[i * (m + 1) + j + 1])
                }
            }
            var i = 0, j = 0
            var startI = 0, startJ = 0
            var open = false
            while i < n || j < m {
                if i < n, j < m, a[i] == b[j] {
                    if open { hunks.append((prefix + startI..<prefix + i, prefix + startJ..<prefix + j)); open = false }
                    i += 1; j += 1
                } else {
                    if !open { startI = i; startJ = j; open = true }
                    if j < m, i == n || table[i * (m + 1) + j + 1] >= table[(i + 1) * (m + 1) + j] { j += 1 } else { i += 1 }
                }
            }
            if open { hunks.append((prefix + startI..<prefix + n, prefix + startJ..<prefix + m)) }
        }
        // UTF-16 offsets of each old line.
        var offsets: [Int] = []
        var offset = 0
        for line in old {
            offsets.append(offset)
            offset += line.text.utf16.count + line.eol.utf16.count
        }
        offsets.append(offset)
        var edits: [TextEdit] = []
        var preview: [PreviewHunk] = []
        for hunk in hunks {
            let oldText = join(Array(old[hunk.old])) as NSString
            let newText = join(Array(new[hunk.new])) as NSString
            // Trim what the hunk's ends share.
            var head = 0
            while head < oldText.length, head < newText.length, oldText.character(at: head) == newText.character(at: head) { head += 1 }
            var tail = 0
            while tail < oldText.length - head, tail < newText.length - head,
                  oldText.character(at: oldText.length - 1 - tail) == newText.character(at: newText.length - 1 - tail) { tail += 1 }
            // Never split a surrogate pair.
            while head > 0, head < oldText.length, UTF16.isTrailSurrogate(oldText.character(at: head)) { head -= 1 }
            while tail > 0, UTF16.isTrailSurrogate(oldText.character(at: oldText.length - tail)) { tail -= 1 }
            let range = NSRange(location: offsets[hunk.old.lowerBound] + head, length: oldText.length - head - tail)
            let replacement = newText.substring(with: NSRange(location: head, length: newText.length - head - tail))
            if range.length > 0 || !replacement.isEmpty { edits.append(TextEdit(range: range, replacement: replacement)) }
            if preview.count < 2 {
                func clip(_ line: Line) -> String { line.text.count > 160 ? String(line.text.prefix(160)) + "…" : line.text }
                preview.append(PreviewHunk(line: hunk.new.lowerBound + 1, before: old[hunk.old].prefix(3).map(clip), after: new[hunk.new].prefix(3).map(clip)))
            }
        }
        return (edits, preview)
    }
}
