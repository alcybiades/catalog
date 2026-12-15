import Foundation

// Spreadsheets, pure: the CSV/TSV reader (RFC 4180, encodings, delimiter
// sniffing), the Excel reader and its number formats, the agent's CSV table
// operations, and the parser's speed on a large generated file. Run with
// `make test`.

setbuf(stdout, nil)
var failures = 0
func check(_ name: String, _ got: String, _ want: String) {
    if got == want { print("PASS \(name)") }
    else { failures += 1; print("FAIL \(name)\n  got:  \(got.debugDescription)\n  want: \(want.debugDescription)") }
}
func checkTrue(_ name: String, _ condition: Bool, _ detail: @autoclosure () -> String = "") {
    if condition { print("PASS \(name)") }
    else { failures += 1; print("FAIL \(name)" + (detail().isEmpty ? "" : " — \(detail())")) }
}

/// Every record's values, as the grid reads them.
func rows(_ data: Data, format: SpreadsheetFormat = .csv) -> [[String]] {
    let text = DelimitedText.decode(data)
    let delimiter = DelimitedText.sniffDelimiter(text.bytes, format: format)
    guard let index = DelimitedIndex.build(text.bytes, delimiter: delimiter) else { return [] }
    return (0..<index.rowCount).map { row in (0..<index.fieldCount(row: row)).map { index.value(row: row, column: $0) } }
}
func rows(_ text: String, format: SpreadsheetFormat = .csv) -> [[String]] { rows(Data(text.utf8), format: format) }
func show(_ rows: [[String]]) -> String { rows.map { $0.map { "[\($0)]" }.joined() }.joined(separator: " / ") }

// MARK: - CSV: RFC 4180

check("csv: plain fields", show(rows("a,b,c\n1,2,3\n")), "[a][b][c] / [1][2][3]")
check("csv: quoted delimiter, doubled quotes", show(rows("name,quote\n\"Doe, Jane\",\"She said \"\"hi\"\"\"\n")),
      "[name][quote] / [Doe, Jane][She said \"hi\"]")
check("csv: a line break inside quotes stays in the field", show(rows("a,b\n\"line 1\nline 2\",x\n")), "[a][b] / [line 1\nline 2][x]")
check("csv: CRLF records", show(rows("a,b\r\n1,2\r\n3,4\r\n")), "[a][b] / [1][2] / [3][4]")
check("csv: CR-only records", show(rows("a,b\r1,2\r")), "[a][b] / [1][2]")
check("csv: CRLF inside quotes is kept", show(rows("a\r\n\"x\r\ny\"\r\n")), "[a] / [x\r\ny]")
check("csv: no final line break", show(rows("a,b\n1,2")), "[a][b] / [1][2]")
check("csv: empty fields and a trailing delimiter", show(rows("a,,c,\n,,,\n")), "[a][][c][] / [][][][]")
check("csv: a blank line is an empty record", show(rows("a\n\nb\n")), "[a] / [] / [b]")
check("csv: ragged rows", show(rows("a,b,c\n1\n1,2,3,4\n")), "[a][b][c] / [1] / [1][2][3][4]")
check("csv: an unclosed quote runs to the end", show(rows("a\n\"open,\nstill\n")), "[a] / [open,\nstill\n]")
check("csv: text after a closing quote is kept", show(rows("\"ab\"c,d\n")), "[abc][d]")
check("csv: quotes inside an unquoted field are literal", show(rows("5\" disk,x\n")), "[5\" disk][x]")
check("csv: an empty quoted field", show(rows("\"\",b\n")), "[][b]")
checkTrue("csv: an empty file has no records", rows("").isEmpty)
let index = DelimitedIndex.build(Data("a,b\n1,2".utf8), delimiter: 44)!
checkTrue("csv: column count is the widest record", index.columnCount == 2 && index.rowCount == 2)
check("csv: a record's source and line break", index.string(index.record(0).content) + "|" + index.string(index.record(0).terminator), "a,b|\n")

// MARK: - Encodings

check("encoding: UTF-8 BOM is dropped", show(rows(Data([0xEF, 0xBB, 0xBF]) + Data("Name,Ö\nx,y\n".utf8))), "[Name][Ö] / [x][y]")
checkTrue("encoding: UTF-8 BOM is remembered", DelimitedText.decode(Data([0xEF, 0xBB, 0xBF]) + Data("a".utf8)).encoding == .utf8BOM)
let utf16 = "Name,City\nZoë,Zürich\n"
check("encoding: UTF-16 LE with a BOM", show(rows(Data([0xFF, 0xFE]) + utf16.data(using: .utf16LittleEndian)!)), "[Name][City] / [Zoë][Zürich]")
check("encoding: UTF-16 BE with a BOM", show(rows(Data([0xFE, 0xFF]) + utf16.data(using: .utf16BigEndian)!)), "[Name][City] / [Zoë][Zürich]")
let noMark = DelimitedText.decode(utf16.data(using: .utf16LittleEndian)!)
checkTrue("encoding: UTF-16 LE without a BOM is recognised", noMark.encoding == .utf16LE && String(decoding: noMark.bytes, as: UTF8.self) == utf16)
let latin = Data("Caf".utf8) + Data([0xE9]) + Data(",na".utf8) + Data([0xEF]) + Data("ve\n".utf8)
let latinText = DelimitedText.decode(latin)
checkTrue("encoding: invalid UTF-8 falls back to Windows Latin 1", latinText.encoding == .windowsLatin1 && show(rows(latin)) == "[Café][naïve]", show(rows(latin)))
checkTrue("encoding: valid UTF-8 stays UTF-8", DelimitedText.decode(Data("Zoë".utf8)).encoding == .utf8)
checkTrue("encoding: UTF-8 validation rejects overlong and surrogate forms",
          !DelimitedText.isValidUTF8(Data([0xC0, 0xAF])) && !DelimitedText.isValidUTF8(Data([0xED, 0xA0, 0x80])) && !DelimitedText.isValidUTF8(Data([0xE2, 0x82])))
for encoding in [DelimitedText.Encoding.utf8, .utf8BOM, .utf16LE, .utf16BE, .windowsLatin1] {
    let round = DelimitedText.decode(DelimitedText.encode("Name,Café\nx,\"y, z\"\n", as: encoding))
    checkTrue("encoding: \(encoding.rawValue) round-trips", round.encoding == encoding && String(decoding: round.bytes, as: UTF8.self) == "Name,Café\nx,\"y, z\"\n")
}

// MARK: - Delimiters

func sniff(_ text: String, _ format: SpreadsheetFormat = .csv) -> String {
    String(UnicodeScalar(DelimitedText.sniffDelimiter(Data(text.utf8), format: format)))
}
check("sniff: commas", sniff("a,b,c\n1,2,3\n"), ",")
check("sniff: semicolons (European CSV, decimal commas)", sniff("Name;Amount;Note\nAda;1,50;x\nBo;2,75;y\n"), ";")
check("sniff: tabs in a .csv", sniff("a\tb\tc\n1\t2\t3\n"), "\t")
check("sniff: pipes", sniff("a|b|c\n1|2|3\n"), "|")
check("sniff: delimiters inside quotes don't count", sniff("\"a;b;c;d\",x\n\"e;f;g\",y\n"), ",")
check("sniff: a .tsv is tab-separated", sniff("a\tb\n1,5\t2\n", .tsv), "\t")
check("sniff: a single column defaults to commas", sniff("just\none\ncolumn\n"), ",")
check("tsv: rows", show(rows("Name\tNote\nAda\t\"x\ty\"\n", format: .tsv)), "[Name][Note] / [Ada][x\ty]")

// MARK: - Numbers in cells

let numbers: [(String, Double?)] = [("42", 42), ("-3.5", -3.5), ("1,234.50", 1234.5), ("$4.50", 4.5), ("€3", 3), ("(12)", -12), ("12%", 0.12),
                                    ("1e-3", 0.001), (" 7 ", 7), ("+2", 2), ("-$5", -5), ("1,2", nil), ("2025-01-31", nil), ("12:30", nil),
                                    ("abc", nil), ("", nil), ("1.2.3", nil), ("12,345,678", 12_345_678), ("555-1234", nil), (".5", 0.5)]
for (text, expected) in numbers {
    checkTrue("number: \"\(text)\"", SheetNumber.parse(text) == expected, "\(String(describing: SheetNumber.parse(text)))")
}

// MARK: - The grid's view of a CSV

let sheet = DelimitedSheet(name: "People", index: DelimitedIndex.build(Data("Name,,Amount\nAda,x,1.5\nBo\n".utf8), delimiter: 44)!, encoding: .utf8)
checkTrue("sheet: the header is the first record", sheet.rowCount == 2 && sheet.columnCount == 3 && sheet.title(ofColumn: 0) == "Name")
check("sheet: an empty header cell is titled by its letter", sheet.title(ofColumn: 1), "B")
checkTrue("sheet: cells, short rows and numbers", sheet.string(row: 0, column: 2) == "1.5" && sheet.number(row: 0, column: 2) == 1.5
          && sheet.string(row: 1, column: 2) == "" && sheet.number(row: 0, column: 0) == nil)
check("column letters", [0, 1, 25, 26, 27, 51, 52, 701, 702].map(SpreadsheetFile.columnName).joined(separator: ","), "A,B,Z,AA,AB,AZ,BA,ZZ,AAA")
checkTrue("column letters read back", SpreadsheetFile.columnIndex(letters: Array("AB12".utf8)) == 27 && SpreadsheetFile.columnIndex(letters: Array("12".utf8)) == nil)

// Progressive loading: checkpoints see a growing prefix, and can stop.
var seen: [Int] = []
let built = DelimitedIndex.build(Data(SpreadsheetFixtures.largeCSV(rows: 5000, columns: 4).utf8), delimiter: 44, checkpointRows: 100) { partial in
    seen.append(partial.rowCount); return true
}
checkTrue("progressive: checkpoints grow geometrically, then the whole file", seen.first == 100 && seen == seen.sorted() && seen.count < 8 && built?.rowCount == 5001,
          "\(seen) \(built?.rowCount ?? -1)")
checkTrue("progressive: a checkpoint can cancel", DelimitedIndex.build(Data("a\nb\nc\n".utf8), delimiter: 44, checkpointRows: 1) { _ in false } == nil)

// MARK: - Number formats

func formatted(_ code: String, _ value: Double, id: Int = -1) -> String { SheetNumberFormat(code: code, id: id).format(value, date1904: false) }
check("format: General integer", formatted("General", 1234), "1234")
check("format: General decimal", formatted("General", 0.1 + 0.2), "0.3")
check("format: General large", formatted("General", 1.5e12), "1.5E+12")
check("format: 0.00", formatted("0.00", 3.14159), "3.14")
check("format: #,##0", formatted("#,##0", 1234567.8), "1,234,568")
check("format: #,##0.00 negative", formatted("#,##0.00", -1234.5), "-1,234.50")
check("format: 0%", formatted("0%", 0.256), "26%")
check("format: 0.00%", formatted("0.00%", 0.256), "25.60%")
check("format: $#,##0.00", formatted("$#,##0.00", 1234.5), "$1,234.50")
check("format: negative section in parentheses", formatted("#,##0 ;(#,##0)", -42), "(42)")
check("format: [$€-407] currency", formatted("[$€-407]#,##0.00", 9.5), "€9.50")
check("format: currency after", formatted("#,##0.00 [$€-1]", 9.5), "9.50 €")
check("format: [Red] colour is dropped", formatted("0.0;[Red]-0.0", -2), "-2.0")
check("format: quoted literal", formatted("\"Total: \"#,##0", 42), "Total: 42")
check("format: scientific", formatted("0.00E+00", 12345.678), "1.23E+04")
check("format: optional decimals", formatted("#,##0.##", 2.5), "2.5")
check("format: zero padding", formatted("000", 7), "007")
check("format: accounting spacing trims", formatted("_(\"$\"* #,##0.00_)", 12), "$12.00")
check("format: text section", formatted("@", 12.5), "12.5")
check("format: yyyy-mm-dd", formatted("yyyy-mm-dd", 45658), "2025-01-01")
check("format: escaped dashes", formatted("yyyy\\-mm\\-dd", 45658), "2025-01-01")
check("format: d mmmm yyyy", formatted("d mmmm yyyy", 45689), "1 February 2025")
check("format: ddd, mmm d", formatted("ddd, mmm d", 45689), "Sat, Feb 1")
check("format: h:mm AM/PM", formatted("h:mm AM/PM", 0.75), "6:00 PM")
check("format: hh:mm:ss (m is minutes)", formatted("hh:mm:ss", 0.5 + 1.0 / 1440 * 5 + 1.0 / 86400 * 7), "12:05:07")
check("format: mm:ss (m before s is minutes)", formatted("mm:ss", 1.0 / 1440 * 3 + 1.0 / 86400 * 9), "03:09")
check("format: [h]:mm elapsed", formatted("[h]:mm", 1.5), "36:00")
check("format: built-in 14 is a date", SheetNumberFormat(code: SheetNumberFormat.builtIn[14]!, id: 14).isDate ? "date" : "number", "date")
check("format: m/d/yyyy", formatted("m/d/yyyy", 45689), "2/1/2025")
check("format: the 1900 leap-year bug", formatted("yyyy-mm-dd", 59), "1900-02-28")
checkTrue("format: dates detected, numbers not", SheetNumberFormat(code: "dd/mm/yy").isDate && !SheetNumberFormat(code: "#,##0.00").isDate
          && !SheetNumberFormat(code: "\"days\" 0").isDate)
check("format: 1904 date system", SheetNumberFormat(code: "yyyy-mm-dd").format(0, date1904: true), "1904-01-01")

// MARK: - Excel workbooks

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("spreadsheet-tests-\(UUID().uuidString)")
try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: folder) }

for deflate in [true, false] {
    let label = deflate ? "deflated" : "stored"
    let url = SpreadsheetFixtures.xlsx(at: folder.appendingPathComponent("Sales-\(label).xlsx"), deflate: deflate)
    do {
        let workbook = try XLSXReader.open(url)
        check("xlsx (\(label)): sheets, chart sheets left out", workbook.sheets.map(\.name).joined(separator: ","), "Sales,Notes,Hidden")
        checkTrue("xlsx (\(label)): hidden sheets are marked", workbook.sheets.map(\.hidden) == [false, false, true])
        checkTrue("xlsx (\(label)): shared strings (entities, rich text, phonetic runs, _x000A_)",
                  workbook.sharedStrings == ["Region", "Date", "Revenue", "Share", "Count", "North", "South & East", "Rich text", "Line\nbreak"],
                  "\(workbook.sharedStrings)")
        let sales = try workbook.sheet(0)
        checkTrue("xlsx (\(label)): rows with cells, gaps kept as row numbers", sales.rowCount == 4 && sales.rowNumbers == [1, 2, 3, 5] && sales.columnCount == 8,
                  "\(sales.rowCount) \(sales.rowNumbers) \(sales.columnCount)")
        let row0 = (0..<8).map { sales.string(row: 0, column: $0) }
        check("xlsx (\(label)): header row", row0.joined(separator: "|"), "Region|Date|Revenue|Share|Count|Note||")
        let row1 = (0..<6).map { sales.string(row: 1, column: $0) }
        check("xlsx (\(label)): date, euro, percent, grouping, boolean", row1.joined(separator: "|"), "North|2025-01-01|€1,234.50|12.5%|1,234,567|TRUE")
        let row2 = (0..<7).map { sales.string(row: 2, column: $0) }
        check("xlsx (\(label)): entity, built-in date, cached formula, error, literal, time, styled blank", row2.joined(separator: "|"),
              "South & East|2/1/2025|99.95|#DIV/0!|Total: 42|12:00|")
        let row3 = (0..<8).map { sales.string(row: 3, column: $0) }
        check("xlsx (\(label)): rich text, scientific, negative percent, sparse formula string", row3.joined(separator: "|"),
              "Rich text|Line\nbreak|1.23E+04|-4.25%||||formula text")
        checkTrue("xlsx (\(label)): numbers keep their values for sorting", sales.number(row: 1, column: 2) == 1234.5 && sales.number(row: 1, column: 1) == 45658
                  && sales.number(row: 0, column: 0) == nil && sales.number(row: 2, column: 3) == nil)
        checkTrue("xlsx (\(label)): column titles are letters; rows keep the sheet's numbers", sales.title(ofColumn: 0) == "A" && sales.title(ofColumn: 7) == "H"
                  && sales.rowLabel(3) == 5)
        checkTrue("xlsx (\(label)): column widths", sales.preferredWidth(ofColumn: 0) == 145 && sales.preferredWidth(ofColumn: 2) == 92.5
                  && sales.preferredWidth(ofColumn: 3) == 92.5 && sales.preferredWidth(ofColumn: 1) == nil)
        let notes = try workbook.sheet(1)
        check("xlsx (\(label)): prefixed elements (x:c), inline strings", (0..<2).flatMap { row in (0..<2).map { notes.string(row: row, column: $0) } }.joined(separator: "|"),
              "Hello & welcome|-3.5|Second|0.001")
    } catch {
        checkTrue("xlsx (\(label)): opens", false, "\(error)")
    }
}
let date1904 = try? XLSXReader.open(SpreadsheetFixtures.xlsx(at: folder.appendingPathComponent("1904.xlsx"), date1904: true)).sheet(0)
check("xlsx: the 1904 date system", date1904?.string(row: 1, column: 1) ?? "", "2029-01-02")
let notZip = folder.appendingPathComponent("Fake.xlsx")
try! Data("not a zip".utf8).write(to: notZip)
checkTrue("xlsx: a file that isn't a zip fails (the viewer falls back to Quick Look)", (try? XLSXReader.open(notZip)) == nil)
let noWorkbook = folder.appendingPathComponent("Empty.xlsx")
SpreadsheetFixtures.writeZip(at: noWorkbook, entries: [("hello.txt", Data("hi".utf8))], deflate: false)
do { _ = try XLSXReader.open(noWorkbook); checkTrue("xlsx: a zip without a workbook fails", false) }
catch { check("xlsx: a zip without a workbook fails", "\(error)", "It has no workbook part (xl/workbook.xml).") }
check("xlsx: relationship targets resolve", [XLSXReader.resolve("worksheets/sheet1.xml", base: "xl"), XLSXReader.resolve("/xl/a.xml", base: "xl"),
                                             XLSXReader.resolve("../media/x.png", base: "xl/drawings")].joined(separator: ","), "xl/worksheets/sheet1.xml,xl/a.xml,xl/media/x.png")
check("xml: entities", XMLScanner.unescape("a &amp; b &lt;c&gt; &#65;&#x42; &bogus; &"), "a & b <c> AB &bogus; &")

// MARK: - The agent's CSV operations

typealias D = DelimitedTables
func edited(_ text: String, _ json: String, delimiter: UInt8 = 44) -> String {
    do {
        let ops = try JSONSerialization.jsonObject(with: Data(json.utf8)) as! [[String: Any]]
        let outcome = try D.apply(ops, to: text, delimiter: delimiter, name: "leads.csv")
        let viaEdits = TextDiff.apply(outcome.edits, to: text)
        if viaEdits != outcome.text { return "EDITS DISAGREE: \(viaEdits.debugDescription)" }
        return outcome.text
    } catch { return "ERROR: \(error)" }
}
func summary(_ text: String, _ json: String) -> String {
    let ops = try! JSONSerialization.jsonObject(with: Data(json.utf8)) as! [[String: Any]]
    return (try? D.apply(ops, to: text, delimiter: 44, name: "leads.csv").summary) ?? "error"
}

let leads = "Name,Company,Stage,Amount\r\nAda Example,\"Org, Inc\",open,1200\r\n\"Bo Placeholder\",Acme,won,300\r\nCy Sample,Initech,open,45\r\n"
check("csv edit: set a cell by key; every other byte kept (CRLF, quotes)",
      edited(leads, #"[{"op":"set_cells","table":1,"updates":[{"row":"Bo Placeholder","column":"Stage","value":"lost"}]}]"#),
      "Name,Company,Stage,Amount\r\nAda Example,\"Org, Inc\",open,1200\r\n\"Bo Placeholder\",Acme,lost,300\r\nCy Sample,Initech,open,45\r\n")
check("csv edit: the table selector is optional", edited("a,b\n1,2\n", #"[{"op":"set_cells","updates":[{"row":"1","column":"b","value":"x"}]}]"#), "a,b\n1,x\n")
check("csv edit: values that need quotes get them",
      edited("Name,Note\nAda,x\n", #"[{"op":"set_cells","updates":[{"row":"Ada","values":{"Note":"says \"hi\", twice\nand more"}}]}]"#),
      "Name,Note\nAda,\"says \"\"hi\"\", twice\nand more\"\n")
check("csv edit: pipes and Markdown are plain text",
      edited("Name,Note\nAda,x\n", #"[{"op":"set_cells","updates":[{"row":"Ada","column":"Note","value":"a | b **c**"}]}]"#), "Name,Note\nAda,a | b **c**\n")
check("csv edit: add a column after another, values by key",
      edited(leads, #"[{"op":"add_column","name":"Notes","after":"Stage","values":{"Cy Sample":"call, Monday"}}]"#),
      "Name,Company,Stage,Notes,Amount\r\nAda Example,\"Org, Inc\",open,,1200\r\n\"Bo Placeholder\",Acme,won,,300\r\nCy Sample,Initech,open,\"call, Monday\",45\r\n")
check("csv edit: rename, delete and move columns",
      edited("a,b,c\n1,2,3\n", #"[{"op":"rename_column","column":"a","to":"A"},{"op":"delete_column","column":"b"},{"op":"move_column","column":"c","position":"start"}]"#),
      "c,A\n3,1\n")
check("csv edit: add rows (objects and arrays), at a position",
      edited("Name,Stage\nAda,open\n", #"[{"op":"add_rows","rows":[{"Name":"Bo","Stage":"won"},["Cy, Jr","open"]],"position":"start"}]"#),
      "Name,Stage\nBo,won\n\"Cy, Jr\",open\nAda,open\n")
check("csv edit: delete rows where", edited(leads, #"[{"op":"delete_rows","where":{"column":"Stage","equals":"open"}}]"#),
      "Name,Company,Stage,Amount\r\n\"Bo Placeholder\",Acme,won,300\r\n")
check("csv edit: sort numerically, descending (records keep their bytes)",
      edited(leads, #"[{"op":"sort","by":[{"column":"Amount","direction":"desc"}]}]"#),
      "Name,Company,Stage,Amount\r\nAda Example,\"Org, Inc\",open,1200\r\n\"Bo Placeholder\",Acme,won,300\r\nCy Sample,Initech,open,45\r\n")
check("csv edit: sort ascending", edited(leads, #"[{"op":"sort","by":"Amount"}]"#),
      "Name,Company,Stage,Amount\r\nCy Sample,Initech,open,45\r\n\"Bo Placeholder\",Acme,won,300\r\nAda Example,\"Org, Inc\",open,1200\r\n")
check("csv edit: move a row", edited("k,v\na,1\nb,2\nc,3\n", #"[{"op":"move_row","row":"c","before":"a"}]"#), "k,v\nc,3\na,1\nb,2\n")
check("csv edit: a missing final line break stays missing", edited("k,v\na,1\nb,2", #"[{"op":"sort","by":[{"column":"k","direction":"desc"}]}]"#), "k,v\nb,2\na,1")
check("csv edit: fill a column (only empty)", edited("k,v\na,\nb,2\n", #"[{"op":"fill_column","column":"v","value":"0","onlyEmpty":true}]"#), "k,v\na,0\nb,2\n")
check("csv edit: a file that quotes everything keeps doing so",
      edited("\"k\",\"v\"\n\"a\",\"1\"\n", #"[{"op":"add_rows","rows":[["b","2"]]}]"#), "\"k\",\"v\"\n\"a\",\"1\"\n\"b\",\"2\"\n")
check("csv edit: a ragged row is padded only where it changes", edited("a,b,c\n1\n2,x,y\n", #"[{"op":"set_cells","updates":[{"row":1,"column":"c","value":"z"}]}]"#),
      "a,b,c\n1,,z\n2,x,y\n")
check("tsv edit: tabs, and a tab in a value is quoted",
      edited("Name\tNote\nAda\tx\n", #"[{"op":"set_cells","updates":[{"row":"Ada","column":"Note","value":"a\tb"}]}]"#, delimiter: 9), "Name\tNote\nAda\t\"a\tb\"\n")
check("csv edit: semicolon files", edited("Name;Amount\nAda;1,50\n", #"[{"op":"set_cells","updates":[{"row":"Ada","column":"Amount","value":"2,75"}]}]"#, delimiter: 59),
      "Name;Amount\nAda;2,75\n")
check("csv edit: the transcript's summary", summary(leads, #"[{"op":"add_column","name":"Notes"},{"op":"set_cells","updates":[{"row":"Ada Example","column":"Notes","value":"x"}]}]"#),
      "Added column Notes to leads.csv; Set 1 cell in leads.csv")
checkTrue("csv edit: Markdown-only ops are refused by name",
          edited(leads, #"[{"op":"set_alignment","column":"Amount","align":"right"}]"#).contains("isn't available for a CSV"))
checkTrue("csv edit: an ambiguous key is an error listing the rows",
          edited("k,v\na,1\na,2\n", #"[{"op":"set_cells","updates":[{"row":"a","column":"v","value":"x"}]}]"#).contains("2 rows"))
checkTrue("csv edit: a failing batch names the op and changes nothing",
          edited(leads, #"[{"op":"add_column","name":"X"},{"op":"set_cells","updates":[{"row":"Nobody","column":"X","value":"1"}]}]"#).hasPrefix("ERROR: ops[1] (set_cells)"))
checkTrue("csv edit: a stale version is refused",
          edited(leads, ##"[{"op":"delete_rows","table":{"ref":"#1","version":"000000000000"},"rows":[1]}]"##).contains("changed since you read it"))
let current = MarkdownTables.fingerprint(leads)
check("csv edit: the current version is accepted",
      edited(leads, "[{\"op\":\"delete_rows\",\"table\":{\"version\":\"\(current)\"},\"rows\":[3]}]"),
      "Name,Company,Stage,Amount\r\nAda Example,\"Org, Inc\",open,1200\r\n\"Bo Placeholder\",Acme,won,300\r\n")
checkTrue("csv edit: an empty file needs a header", edited("", #"[{"op":"add_rows","rows":[["a"]]}]"#).contains("needs a header"))
let quoted = D.parse("a,\"b\"\n\"1\",2\n", delimiter: 44)
checkTrue("csv parse: values, raw sources and line breaks", quoted.records.indices.map { quoted.fields($0).map(\.value) } == [["a", "b"], ["1", "2"]]
          && quoted.fields(0)[1].raw == "\"b\"" && quoted.records[0].eol == "\n" && quoted.finalTerminator == "\n" && D.render(quoted) == "a,\"b\"\n\"1\",2\n")

// MARK: - Speed (100,000 rows × 20 columns)

let big = SpreadsheetFixtures.largeCSV(rows: 100_000, columns: 20)
let bigData = Data(big.utf8)
var clock = Date()
let decoded = DelimitedText.decode(bigData)
let decodeTime = Date().timeIntervalSince(clock)
clock = Date()
let bigIndex = DelimitedIndex.build(decoded.bytes, delimiter: DelimitedText.sniffDelimiter(decoded.bytes, format: .csv))!
let indexTime = Date().timeIntervalSince(clock)
checkTrue("speed: 100k × 20 indexed", bigIndex.rowCount == 100_001 && bigIndex.columnCount == 20)
check("speed: a quoted name reads back", bigIndex.value(row: 7, column: 1), "Person 7, \"Jr\"")
let finder = DelimitedIndex.build(Data("a,b\nHello,World\nzürich,x\nplain,text\n".utf8), delimiter: 44)!
checkTrue("find prefilter: a hit ignoring ASCII case", finder.mightContain(row: 1, needle: Array("world".utf8)))
checkTrue("find prefilter: non-ASCII rows can't be ruled out (accents)", finder.mightContain(row: 2, needle: Array("zurich".utf8)))
checkTrue("find prefilter: an ASCII row without it is skipped", !finder.mightContain(row: 3, needle: Array("world".utf8)))
// A screen of cells (45 rows × 20 columns), as a scroll step decodes them.
clock = Date()
var characters = 0
for step in 0..<200 {
    let top = step * 500
    for row in top..<(top + 45) { for column in 0..<20 { characters += bigIndex.value(row: row + 1, column: column).utf8.count } }
}
let screenTime = Date().timeIntervalSince(clock) / 200
let bigSheet = DelimitedSheet(name: "big", index: bigIndex, encoding: .utf8)
clock = Date()
let keys = (0..<bigSheet.rowCount).map { bigSheet.number(row: $0, column: 2) ?? .nan }
let numberTime = Date().timeIntervalSince(clock)
print(String(format: "SPEED csv %.1f MB: decode+validate %.0f ms, index %.0f ms, one screen of cells %.2f ms, a column's numbers %.0f ms",
             Double(bigData.count) / 1_048_576, decodeTime * 1000, indexTime * 1000, screenTime * 1000, numberTime * 1000))
checkTrue("speed: indexing 100k rows takes under 1.5 s", indexTime < 1.5, "\(indexTime)")
checkTrue("speed: a screen of cells decodes in under 8 ms", screenTime < 0.008 && keys.count == 100_000 && characters > 0, "\(screenTime)")
let bigXLSX = SpreadsheetFixtures.largeXLSX(at: folder.appendingPathComponent("Big.xlsx"), rows: 20_000, columns: 10)
clock = Date()
let bigCells = try? XLSXReader.open(bigXLSX).sheet(0)
let xlsxTime = Date().timeIntervalSince(clock)
print(String(format: "SPEED xlsx 20k × 10: open and read %.0f ms", xlsxTime * 1000))
checkTrue("speed: a 20k-row workbook reads", bigCells?.rowCount == 20_000 && bigCells?.columnCount == 10 && bigCells?.string(row: 4, column: 0) == "Name 5")
clock = Date()
let csvOutcome = try? D.apply([["op": "set_cells", "updates": [["row": "99999", "column": "Field 5", "value": "edited"]]]], to: big, delimiter: 44, name: "big.csv")
let agentTime = Date().timeIntervalSince(clock)
print(String(format: "SPEED agent set_cells on the 100k-row CSV: %.0f ms", agentTime * 1000))
checkTrue("speed: an agent edit on 100k rows is one minimal edit", csvOutcome?.edits.count == 1 && csvOutcome?.edits.first?.replacement.contains("edited") == true)

print(failures == 0 ? "ALL SPREADSHEET TESTS PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
