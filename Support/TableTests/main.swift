import Foundation

// The assistant's table engine (MarkdownTables): parsing, addressing,
// every operation, and byte-exact write-back. Pure; run with `make test`.

var failures = 0
func check(_ name: String, _ got: String, _ want: String) {
    if got == want { print("PASS \(name)") }
    else { failures += 1; print("FAIL \(name)\n  got:  \(got.debugDescription)\n  want: \(want.debugDescription)") }
}
func checkTrue(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition { print("PASS \(name)") }
    else { failures += 1; print("FAIL \(name)" + (detail().isEmpty ? "" : " — \(detail())")) }
}

typealias T = MarkdownTables

/// Applies ops given as JSON (as an agent sends them).
func edit(_ text: String, _ json: String) throws -> T.EditOutcome {
    let ops = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [[String: Any]]
    return try T.apply(ops, to: text)
}
func edited(_ text: String, _ json: String) -> String {
    do {
        let outcome = try edit(text, json)
        // The minimal edits reproduce the full result.
        let viaEdits = TextDiff.apply(outcome.edits, to: text)
        if viaEdits != outcome.text { return "EDITS DISAGREE: \(viaEdits.debugDescription)" }
        return outcome.text
    } catch { return "ERROR: \(error)" }
}
func failure(_ text: String, _ json: String) -> String {
    do { _ = try edit(text, json); return "(no error)" } catch { return "\(error)" }
}

// MARK: - Parsing

let simple = "# Leads\n\n| Name | Status |\n|------|--------|\n| Ada Example | open |\n| Bo Placeholder | won |\n\nAfter.\n"
let parsed = T.parse(simple)
checkTrue("parse: one table", parsed.count == 1)
check("parse: headers", parsed[0].headers.joined(separator: ","), "Name,Status")
check("parse: heading path", parsed[0].headingPath.joined(separator: ">"), "Leads")
check("parse: ref is the heading", parsed[0].ref, "Leads")
checkTrue("parse: body rows", parsed[0].bodyCount == 2)
checkTrue("parse: start line", parsed[0].startLine == 2)
checkTrue("parse: key column is Name", parsed[0].keyColumn == 0)

let fenced = "```\n| a | b |\n|---|---|\n| 1 | 2 |\n```\n\n~~~~md\n| c | d |\n|---|---|\n~~~~\n"
checkTrue("parse: a table in fenced code is not a table", T.parse(fenced).isEmpty)
let frontMatter = "---\ntitle: x\n| a | b |\n|---|---|\n---\n\n| c | d |\n|---|---|\n| 1 | 2 |\n"
checkTrue("parse: front matter is skipped", T.parse(frontMatter).count == 1 && T.parse(frontMatter)[0].headers == ["c", "d"])

let quoted = "> Quote\n>\n> | a | b |\n> |---|---|\n> | 1 | 2 |\n\nText\n"
let quotedTables = T.parse(quoted)
checkTrue("parse: a table in a blockquote", quotedTables.count == 1 && quotedTables[0].quoteDepth == 1 && quotedTables[0].bodyCount == 1)
let listed = "- item\n\n  | a | b |\n  |---|---|\n  | 1 | 2 |\n"
checkTrue("parse: a table indented under a list item", T.parse(listed).count == 1)
checkTrue("parse: four-space indent is code", T.parse("    | a | b |\n    |---|---|\n").isEmpty)
checkTrue("parse: no pipes in the delimiter row is not a table", T.parse("a\n---\n").isEmpty)
checkTrue("parse: header/delimiter count mismatch is not a table", T.parse("| a | b |\n|---|\n").isEmpty)

let escaped = "| Code | Note |\n|---|---|\n| `a \\| b` | x \\| y |\n"
let escapedTable = T.parse(escaped)[0]
check("parse: escaped pipes stay in one cell", escapedTable.value(row: 2, column: 0), "`a | b`")
check("parse: escaped pipe in text", escapedTable.value(row: 2, column: 1), "x | y")
check("plain text drops code ticks", T.plainText(escapedTable.value(row: 2, column: 0)), "a | b")

let noPipes = "Name | Status\n--- | ---\nAda | open\n"
let noPipesTable = T.parse(noPipes)[0]
checkTrue("parse: no outer pipes", noPipesTable.bodyCount == 1 && !noPipesTable.rows[0].leadingPipe)
check("parse: no outer pipes value", noPipesTable.value(row: 2, column: 1), "open")

let ragged = "| a | b | c |\n|---|---|---|\n| 1 |\n| 1 | 2 | 3 | 4 |\n|  | | |\n"
let raggedTable = T.parse(ragged)[0]
check("parse: ragged row's missing cells read empty", raggedTable.value(row: 2, column: 2), "")
check("parse: empty cells read empty", raggedTable.value(row: 4, column: 0), "")

let crlf = "Intro\r\n\r\n| a | b |\r\n|---|---|\r\n| 1 | 2 |\r\n"
checkTrue("parse: CRLF", T.parse(crlf).count == 1 && T.parse(crlf)[0].eols.allSatisfy { $0 == "\r\n" })
let eof = "| a | b |\n|---|---|\n| 1 | 2 |"
checkTrue("parse: table at EOF without newline", T.parse(eof).count == 1 && T.parse(eof)[0].eols.last == "")

// Round trips: lines join back to the exact text.
for (name, text) in [("simple", simple), ("crlf", crlf), ("eof", eof), ("quoted", quoted), ("ragged", ragged), ("mixed", "a\r\nb\nc\rd")] {
    check("lines round-trip: \(name)", T.join(T.lines(of: text)), text)
    for table in T.parse(text) {
        let original = T.lines(of: text)[table.startLine..<table.endLine].map(\.text)
        check("rows render back exactly: \(name)", table.rows.map(\.rendered).joined(separator: "\n"), original.joined(separator: "\n"))
    }
}

// Headings: nesting, setext, ordinals, names.
let nested = """
# Western
## Tier 1
| Name | Org |
|---|---|
| Ada Example | Acme |

| Name | Org |
|---|---|
| Cy Sample | Beta |
## Tier 2
<!-- table: tier-two -->
| Name | Org |
|---|---|
| Di Demo | Gamma |

Eastern
=======
### Tier 1
| ID | Name |
|---|---|
| 7 | Ed Test |

"""
let nestedTables = T.parse(nested)
checkTrue("headings: four tables", nestedTables.count == 4)
check("headings: refs", nestedTables.map(\.ref).joined(separator: " | "), "Western > Tier 1 #1 | Western > Tier 1 #2 | tier-two | Eastern > Tier 1")
check("headings: setext heading path", nestedTables[3].headingPath.joined(separator: ">"), "Eastern>Tier 1")
checkTrue("key column: ID beats a later Name", nestedTables[3].keyColumn == 0)
check("name comment", nestedTables[2].name ?? "", "tier-two")

func select(_ selector: Any, single: Bool = false) -> String {
    do { return try T.select(selector, in: nestedTables, single: single).map { String(nestedTables[$0].index) }.joined(separator: ",") }
    catch { return "ERROR: \(error)" }
}
check("select: index", select(2), "2")
check("select: #index", select("#3"), "3")
check("select: name", select("tier-two"), "3")
check("select: full path", select("Western > Tier 2"), "3")
check("select: path with ordinal", select("Western > Tier 1 #2"), "2")
check("select: path suffix spans sections", select("Tier 1"), "1,2,4")
checkTrue("select: a single-table ambiguity lists candidates", select("Tier 1", single: true).contains("matches 3 tables"))
check("select: all", select("all"), "1,2,3,4")
check("select: hasColumns", select(["hasColumns": ["org"]]), "1,2,3")
check("select: under", select(["under": "Eastern"]), "4")
check("select: under + hasColumns", select(["under": "Western", "hasColumns": ["Name"]]), "1,2,3")
check("select: headers exactly", select(["headers": ["ID", "Name"]]), "4")
check("select: list", select([1, "tier-two"]), "1,3")
checkTrue("select: missing lists the tables", select("Southern").contains("Tables: #1 Western > Tier 1 #1"))

// MARK: - Operations

// add_column on a compact table keeps untouched cells' bytes.
let compact = "| Name | Status |\n|---|---|\n| Ada Example | open |\n| **Bo Placeholder** | won |\n"
check("add_column: compact, at the end",
      edited(compact, #"[{"op":"add_column","tables":"all","name":"Notes"}]"#),
      "| Name | Status | Notes |\n|---|---|---|\n| Ada Example | open | |\n| **Bo Placeholder** | won | |\n")
check("add_column: after a column, with a default",
      edited(compact, #"[{"op":"add_column","tables":"all","name":"Owner","after":"Name","default":"me"}]"#),
      "| Name | Owner | Status |\n|---|---|---|\n| Ada Example | me | open |\n| **Bo Placeholder** | me | won |\n")
check("add_column: values by key, Markdown stripped for matching",
      edited(compact, #"[{"op":"add_column","tables":"all","name":"Notes","values":{"bo placeholder":"call | back\nsoon"}}]"#),
      "| Name | Status | Notes |\n|---|---|---|\n| Ada Example | open | |\n| **Bo Placeholder** | won | call \\| back<br>soon |\n")
checkTrue("add_column: an unknown key is an error",
          failure(compact, #"[{"op":"add_column","tables":"all","name":"Notes","values":{"Nobody":"x"}}]"#).contains("no row matches \"Nobody\""))
checkTrue("add_column: an existing column is an error by default",
          failure(compact, #"[{"op":"add_column","tables":"all","name":"status"}]"#).contains("ifExists"))
check("add_column: ifExists skip",
      edited(compact, #"[{"op":"add_column","tables":"all","name":"Status","ifExists":"skip"}]"#), compact)

// Aligned tables are re-padded as a whole.
let aligned = "| Name        | Status |\n| ----------- | ------ |\n| Ada Example | open   |\n| Bo          | won    |\n"
checkTrue("style: aligned detected", T.isAligned(T.parse(aligned)[0]))
checkTrue("style: compact not aligned", !T.isAligned(T.parse(compact)[0]))
check("add_column: aligned table stays aligned",
      edited(aligned, #"[{"op":"add_column","tables":"all","name":"Notes","values":{"Bo":"follow up in January"}}]"#),
      "| Name        | Status | Notes                |\n| ----------- | ------ | -------------------- |\n| Ada Example | open   |                      |\n| Bo          | won    | follow up in January |\n")
check("set_cells: aligned table re-pads when a cell grows",
      edited(aligned, #"[{"op":"set_cells","table":1,"updates":[{"row":"Bo","column":"Status","value":"negotiating"}]}]"#),
      "| Name        | Status      |\n| ----------- | ----------- |\n| Ada Example | open        |\n| Bo          | negotiating |\n")
let wide = "| Name | City |\n| ---- | ---- |\n| 李雷 | 北京 |\n"
checkTrue("style: CJK width counts double", T.isAligned(T.parse(wide)[0]))
check("display width: CJK, emoji, combining", "\(T.displayWidth("北京"))/\(T.displayWidth("🙂"))/\(T.displayWidth("é"))/\(T.displayWidth("👍🏽"))", "4/2/1/2")
check("aligned with CJK stays aligned",
      edited(wide, #"[{"op":"set_cells","table":1,"updates":[{"row":"李雷","column":"City","value":"上海市"}]}]"#),
      "| Name | City   |\n| ---- | ------ |\n| 李雷 | 上海市 |\n")
let alignedRight = "| Item | Qty |\n| :--- | --: |\n| a    |   1 |\n| b    |  20 |\n"
check("aligned: alignment colons and right padding kept",
      edited(alignedRight, #"[{"op":"add_rows","table":1,"rows":[{"Item":"ccc","Qty":300}]}]"#),
      "| Item | Qty |\n| :--- | --: |\n| a    |   1 |\n| b    |  20 |\n| ccc  | 300 |\n")

// Other tables and prose stay byte-identical; CRLF kept.
let two = "Intro\r\n\r\n| A | B |\r\n|---|---|\r\n| 1 | 2 |\r\n\r\nMiddle  \r\n\r\n|x|y|\r\n|-|-|\r\n|3|4|"
let twoOut = edited(two, #"[{"op":"set_cells","table":2,"updates":[{"row":1,"column":"y","value":"40"}]}]"#)
check("CRLF, compact without padding, EOF without newline", twoOut, two.replacingOccurrences(of: "|3|4|", with: "|3|40|"))
let twoAdd = edited(two, #"[{"op":"add_rows","table":2,"rows":[["5","6"]]}]"#)
check("add_rows at EOF keeps CRLF and no final newline", twoAdd, two + "\r\n|5|6|")

// set_cells by key, by index, by filter; ambiguity.
let dupes = "| Name | Email | Notes |\n|---|---|---|\n| Ann Sample | a@example.com | |\n| Ann Sample | b@example.com | |\n| [Cy Demo](https://example.com) | c@example.com | |\n"
check("set_cells: link text matches the key",
      edited(dupes, #"[{"op":"set_cells","table":1,"updates":[{"row":"Cy Demo","column":"Notes","value":"follow up in January"}]}]"#),
      dupes.replacingOccurrences(of: "c@example.com | |", with: "c@example.com | follow up in January |"))
checkTrue("set_cells: duplicate keys are an error listing the rows",
          failure(dupes, #"[{"op":"set_cells","table":1,"updates":[{"row":"ann sample","column":"Notes","value":"x"}]}]"#).contains("rows 1, 2"))
check("set_cells: disambiguate by another column",
      edited(dupes, #"[{"op":"set_cells","table":1,"updates":[{"row":{"key":"b@example.com","column":"Email"},"column":"Notes","value":"x"}]}]"#),
      dupes.replacingOccurrences(of: "b@example.com | |", with: "b@example.com | x |"))
check("set_cells: row index and values object",
      edited(dupes, #"[{"op":"set_cells","table":1,"row":2,"values":{"Notes":"y"}}]"#),
      dupes.replacingOccurrences(of: "b@example.com | |", with: "b@example.com | y |"))
checkTrue("set_cells: a near miss suggests the right key",
          failure(dupes, #"[{"op":"set_cells","table":1,"updates":[{"row":"Cy","column":"Notes","value":"x"}]}]"#).contains("Did you mean \"Cy Demo\""))
checkTrue("set_cells: unknown column lists the columns",
          failure(dupes, #"[{"op":"set_cells","table":1,"updates":[{"row":1,"column":"Phone","value":"x"}]}]"#).contains("Columns: 1 Name, 2 Email, 3 Notes"))
check("set_cells: ragged row grows to the column",
      edited(ragged, #"[{"op":"set_cells","table":1,"updates":[{"row":1,"column":"c","value":"z"}]}]"#),
      ragged.replacingOccurrences(of: "| 1 |\n", with: "| 1 | | z |\n"))

// Rows: add, delete, move.
check("add_rows: after a key, objects and arrays",
      edited(compact, #"[{"op":"add_rows","table":1,"rows":[{"Name":"Cy Demo"},["Di Demo","new"]],"after":"Ada Example"}]"#),
      "| Name | Status |\n|---|---|\n| Ada Example | open |\n| Cy Demo | |\n| Di Demo | new |\n| **Bo Placeholder** | won |\n")
check("delete_rows: by key and where",
      edited(compact, #"[{"op":"delete_rows","table":1,"where":{"column":"Status","equals":"won"}}]"#),
      "| Name | Status |\n|---|---|\n| Ada Example | open |\n")
check("move_row: to the start",
      edited(compact, #"[{"op":"move_row","table":1,"row":"Bo Placeholder","position":"start"}]"#),
      "| Name | Status |\n|---|---|\n| **Bo Placeholder** | won |\n| Ada Example | open |\n")
check("move_row: last row at EOF keeps no final newline",
      edited(eof + "\n| 3 | 4 |", #"[{"op":"move_row","table":1,"row":2,"position":1}]"#),
      "| a | b |\n|---|---|\n| 3 | 4 |\n| 1 | 2 |")

// Columns: rename, delete, move, alignment, fill.
check("rename_column", edited(compact, #"[{"op":"rename_column","tables":"all","column":"Status","to":"Stage"}]"#),
      compact.replacingOccurrences(of: "| Name | Status |", with: "| Name | Stage |"))
check("delete_column", edited(compact, #"[{"op":"delete_column","tables":"all","column":2}]"#),
      "| Name |\n|---|\n| Ada Example |\n| **Bo Placeholder** |\n")
check("move_column: before", edited(compact, #"[{"op":"move_column","tables":"all","column":"Status","before":"Name"}]"#),
      "| Status | Name |\n|---|---|\n| open | Ada Example |\n| won | **Bo Placeholder** |\n")
check("move_column: no outer pipes", edited(noPipes, #"[{"op":"move_column","table":1,"column":"Name","position":2}]"#),
      "Status | Name\n--- | ---\nopen | Ada\n")
check("add_column: no outer pipes, at the start", edited(noPipes, #"[{"op":"add_column","table":1,"name":"N","position":1,"default":"1"}]"#),
      "N | Name | Status\n--- | --- | ---\n1 | Ada | open\n")
check("set_alignment", edited(compact, #"[{"op":"set_alignment","tables":"all","column":"Status","align":"right"}]"#),
      compact.replacingOccurrences(of: "|---|---|", with: "|---|--:|"))
check("fill_column: constant only where empty",
      edited(dupes, #"[{"op":"fill_column","tables":"all","column":"Notes","value":"tbd","onlyEmpty":true}]"#),
      dupes.replacingOccurrences(of: ".com | |", with: ".com | tbd |"))
check("fill_column: copy from a column",
      edited(compact, #"[{"op":"add_column","tables":"all","name":"Copy"},{"op":"fill_column","tables":"all","column":"Copy","copyFrom":"Status"}]"#),
      "| Name | Status | Copy |\n|---|---|---|\n| Ada Example | open | open |\n| **Bo Placeholder** | won | won |\n")
check("fill_column: literal find/replace",
      edited(compact, #"[{"op":"fill_column","tables":"all","column":"Status","find":"o","replace":"0"}]"#),
      compact.replacingOccurrences(of: "| open |", with: "| 0pen |").replacingOccurrences(of: "| won |", with: "| w0n |"))

// Sort.
let numbers = "| Name | Score | Joined |\n|---|---|---|\n| a | 10 | 2024-03-01 |\n| b | 9 | Jan 5, 2023 |\n| c |  | 2025-01-01 |\n| d | 1,200 | 2022-12-31 |\n"
check("sort: auto numeric, blanks last",
      edited(numbers, #"[{"op":"sort","table":1,"by":[{"column":"Score"}]}]"#),
      "| Name | Score | Joined |\n|---|---|---|\n| b | 9 | Jan 5, 2023 |\n| a | 10 | 2024-03-01 |\n| d | 1,200 | 2022-12-31 |\n| c |  | 2025-01-01 |\n")
check("sort: dates descending",
      edited(numbers, #"[{"op":"sort","table":1,"by":[{"column":"Joined","direction":"desc"}]}]"#),
      "| Name | Score | Joined |\n|---|---|---|\n| c |  | 2025-01-01 |\n| a | 10 | 2024-03-01 |\n| b | 9 | Jan 5, 2023 |\n| d | 1,200 | 2022-12-31 |\n")
check("sort: natural text", edited("| f |\n|---|\n| item10 |\n| item9 |\n| Item1 |\n", #"[{"op":"sort","table":1,"by":"f"}]"#),
      "| f |\n|---|\n| Item1 |\n| item9 |\n| item10 |\n")
checkTrue("sort: forcing number on text explains",
          failure(compact, #"[{"op":"sort","table":1,"by":[{"column":"Status","type":"number"}]}]"#).contains("isn't a number"))

// Naming and creating tables.
check("name_table: writes the comment",
      edited(simple, #"[{"op":"name_table","table":1,"name":"leads"}]"#),
      simple.replacingOccurrences(of: "\n\n| Name", with: "\n\n<!-- table: leads -->\n| Name"))
check("name_table: in a blockquote", edited(quoted, #"[{"op":"name_table","table":1,"name":"q"}]"#),
      quoted.replacingOccurrences(of: ">\n> | a", with: ">\n> <!-- table: q -->\n> | a"))
let renamedTwice = edited(edited(simple, #"[{"op":"name_table","table":1,"name":"leads"}]"#), #"[{"op":"name_table","table":"leads","name":"people"}]"#)
checkTrue("name_table: renaming replaces the comment", renamedTwice.contains("<!-- table: people -->") && !renamedTwice.contains("leads -->"))
check("create_table: under a heading",
      edited("# A\n\nText.\n\n# B\n", #"[{"op":"create_table","under":"A","headers":["Name","Qty"],"rows":[["x",1]],"alignments":["left","right"]}]"#),
      "# A\n\nText.\n\n| Name | Qty |\n| :--- | --: |\n| x    |   1 |\n\n# B\n")
check("create_table: at the end of a file without newline",
      edited("Text", #"[{"op":"create_table","headers":["a"],"name":"t"}]"#),
      "Text\n\n<!-- table: t -->\n| a   |\n| --- |")

// Atomicity, errors, reports, versions.
let batchError = failure(compact, #"[{"op":"add_column","tables":"all","name":"Notes"},{"op":"set_cells","table":1,"updates":[{"row":"Nobody","column":"Notes","value":"x"}]}]"#)
checkTrue("atomic: an error names the op and says nothing changed", batchError.hasPrefix("ops[1] (set_cells): updates[0]: no row") && batchError.hasSuffix("Nothing was changed."), batchError)
checkTrue("ops: unknown op lists the ops", failure(compact, #"[{"op":"frobnicate"}]"#).contains("Ops: add_column"))
let version = T.parse(compact)[0].version
checkTrue("version: a matching version applies", edited(compact, #"[{"op":"set_cells","table":{"index":1,"version":"\#(version)"},"updates":[{"row":1,"column":2,"value":"x"}]}]"#).contains("| x |"))
checkTrue("version: a stale version is refused with re-read advice",
          failure(compact, #"[{"op":"set_cells","table":{"index":1,"version":"000000000000"},"updates":[{"row":1,"column":2,"value":"x"}]}]"#).contains("Re-read"))
checkTrue("version: changes with the table", T.parse(compact)[0].version != T.parse(compact.replacingOccurrences(of: "open", with: "shut"))[0].version)

// The motivating case: one column across many tables under nested headings.
var many = "---\ntags: [leads]\n---\n\n# Leads\n\nSome prose with a | pipe.\n\n"
for region in ["Western", "Eastern"] {
    many += "## \(region)\n\n"
    for tier in 1...11 {
        many += "### Tier \(tier)\n\n| Name | Company | Stage |\n|------|---------|-------|\n"
        for person in 1...3 { many += "| Person \(region.prefix(1))\(tier)-\(person) | Org \(tier) | open |\n" }
        many += "\nNotes about tier \(tier).\n\n"
    }
}
many += "```\n| Name | Not a table |\n|---|---|\n```\n\n| Metric | Value |\n|---|---|\n| total | 66 |\n"
let manyTables = T.parse(many)
checkTrue("22 tables: parsed (plus the metrics table)", manyTables.count == 23)
let bulk = try! edit(many, #"[{"op":"add_column","tables":{"hasColumns":["Name"]},"name":"Notes"}]"#)
check("22 tables: one call's summary", bulk.summary, "Added column Notes to 22 tables")
let bulkTables = T.parse(bulk.text)
checkTrue("22 tables: each has Notes", bulkTables.filter { $0.headers.last == "Notes" }.count == 22)
checkTrue("22 tables: the metrics table is untouched", bulkTables.last?.headers == ["Metric", "Value"])
checkTrue("22 tables: 22 minimal edits", bulk.edits.count == 22, "\(bulk.edits.count)")
func nonTableLines(_ text: String) -> [String] { T.lines(of: text).map(\.text).filter { !$0.hasPrefix("|") || $0.contains("Not a table") || $0.hasPrefix("|---|---|") } }
checkTrue("22 tables: prose, front matter and fences byte-identical", nonTableLines(bulk.text) == nonTableLines(many))
checkTrue("22 tables: the edits only touch table rows", bulk.edits.allSatisfy { !$0.replacement.contains("\n#") })
checkTrue("22 tables: preview is short", bulk.preview.count <= 2 && bulk.preview.allSatisfy { $0.after.count <= 3 })
let unchangedLines = Set(T.lines(of: many).map(\.text)).subtracting(T.lines(of: bulk.text).map(\.text))
checkTrue("22 tables: only table rows changed", unchangedLines.allSatisfy { $0.hasPrefix("|") }, "\(unchangedLines.prefix(3))")
let afterCell = edited(bulk.text, #"[{"op":"set_cells","table":"Eastern > Tier 4","updates":[{"row":"Person E4-2","column":"Notes","value":"follow up in January"}]}]"#)
checkTrue("22 tables: a cell by heading path and key", afterCell.contains("| Person E4-2 | Org 4 | open | follow up in January |"))

print(failures == 0 ? "ALL TABLE TESTS PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
