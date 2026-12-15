import Foundation

/// Reads an Excel workbook (`.xlsx`, Office Open XML) for the grid: the zip
/// (`ZipArchive`), `workbook.xml` and its relationships for the sheets,
/// `sharedStrings.xml`, `styles.xml` for number formats, and each sheet's
/// cells with their cached values. Formulas aren't evaluated (their last
/// saved results show); charts, merged cells and styling beyond number
/// formats are ignored. Off the main thread; a workbook that can't be read
/// throws, and the viewer falls back to Quick Look.
enum XLSXReader {
    struct Failure: Error, Equatable, CustomStringConvertible {
        var message: String
        init(_ message: String) { self.message = message }
        var description: String { message }
    }

    struct SheetInfo: Equatable {
        var name: String
        /// The sheet's part in the zip, e.g. `xl/worksheets/sheet1.xml`.
        var path: String
        var hidden: Bool
    }

    /// A workbook's sheets and what reading any of them needs.
    struct Workbook {
        let archive: ZipArchive
        let sheets: [SheetInfo]
        let sharedStrings: [String]
        /// Number formats by cell style (`s`), from `cellXfs`.
        let styles: [SheetNumberFormat]
        let date1904: Bool

        func sheet(_ index: Int) throws -> CellSheet {
            guard sheets.indices.contains(index) else { throw Failure("There is no sheet \(index + 1).") }
            let info = sheets[index]
            guard let data = XLSXReader.entry(archive, info.path) else {
                throw Failure("The sheet “\(info.name)” is missing from the workbook.")
            }
            return XLSXReader.parseSheet(data, name: info.name, sharedStrings: sharedStrings, styles: styles, date1904: date1904)
        }
    }

    static func open(_ url: URL) throws -> Workbook {
        guard let archive = ZipArchive(url: url) else { throw Failure("It isn’t a readable Excel workbook (not a zip).") }
        // The workbook part: from the package relationships, else the usual place.
        var workbookPath = "xl/workbook.xml"
        if let rels = entry(archive, "_rels/.rels") {
            for relation in relationships(rels) where relation.type.hasSuffix("/officeDocument") {
                workbookPath = resolve(relation.target, base: "")
            }
        }
        guard let workbookData = entry(archive, workbookPath) else { throw Failure("It has no workbook part (xl/workbook.xml).") }
        let base = (workbookPath as NSString).deletingLastPathComponent
        let relsPath = (base.isEmpty ? "" : base + "/") + "_rels/" + (workbookPath as NSString).lastPathComponent + ".rels"
        var targets: [String: (type: String, target: String)] = [:]
        var sharedPath = (base.isEmpty ? "" : base + "/") + "sharedStrings.xml"
        var stylesPath = (base.isEmpty ? "" : base + "/") + "styles.xml"
        if let rels = entry(archive, relsPath) {
            for relation in relationships(rels) {
                targets[relation.id] = (relation.type, resolve(relation.target, base: base))
                if relation.type.hasSuffix("/sharedStrings") { sharedPath = resolve(relation.target, base: base) }
                if relation.type.hasSuffix("/styles") { stylesPath = resolve(relation.target, base: base) }
            }
        }
        var sheets: [SheetInfo] = []
        var date1904 = false
        XMLWalker.walk(workbookData, start: { name, attributes in
            switch name {
            case "workbookPr":
                date1904 = ["1", "true"].contains(attributes["date1904"]?.lowercased() ?? "")
            case "sheet":
                let id = attributes.first { $0.key == "r:id" || $0.key.hasSuffix(":id") }?.value ?? ""
                guard let target = targets[id] else { return }
                // Chart sheets and dialog sheets have no cells.
                guard target.type.hasSuffix("/worksheet") else { return }
                let state = attributes["state"] ?? ""
                sheets.append(SheetInfo(name: attributes["name"] ?? "Sheet \(sheets.count + 1)", path: target.target,
                                        hidden: state == "hidden" || state == "veryHidden"))
            default: break
            }
        })
        guard !sheets.isEmpty else { throw Failure("The workbook has no sheets with cells.") }
        let shared = entry(archive, sharedPath).map(sharedStrings) ?? []
        let styles = entry(archive, stylesPath).map(numberFormats) ?? []
        return Workbook(archive: archive, sheets: sheets, sharedStrings: shared, styles: styles, date1904: date1904)
    }

    /// Every sheet as tab-separated text under a `# Sheet: name` line (for
    /// the assistant's file reading), cut off at `characterLimit`.
    static func text(_ url: URL, characterLimit: Int) throws -> String {
        let workbook = try open(url)
        var out = ""
        for index in workbook.sheets.indices {
            let sheet = try workbook.sheet(index)
            out += "# Sheet: \(sheet.name) (\(sheet.rowCount) rows × \(sheet.columnCount) columns\(workbook.sheets[index].hidden ? ", hidden" : ""))\n"
            out += SheetText.tsv(sheet, limit: characterLimit - out.count) + "\n"
            if out.count >= characterLimit { return out + "… (truncated at \(characterLimit) characters)" }
        }
        return out
    }

    /// An entry by name, matching case when the exact name is missing.
    static func entry(_ archive: ZipArchive, _ name: String) -> Data? {
        if let data = archive.data(name) { return data }
        let lower = name.lowercased()
        guard let match = archive.names.first(where: { $0.lowercased() == lower }) else { return nil }
        return archive.data(match)
    }

    /// A relationship target against the folder of the part it belongs to.
    static func resolve(_ target: String, base: String) -> String {
        if target.hasPrefix("/") { return String(target.dropFirst()) }
        var parts = base.isEmpty ? [] : base.split(separator: "/").map(String.init)
        for part in target.split(separator: "/") {
            if part == ".." { if !parts.isEmpty { parts.removeLast() } } else if part != "." { parts.append(String(part)) }
        }
        return parts.joined(separator: "/")
    }

    static func relationships(_ data: Data) -> [(id: String, type: String, target: String)] {
        var result: [(String, String, String)] = []
        XMLWalker.walk(data, start: { name, attributes in
            guard name == "Relationship", attributes["TargetMode"] != "External" else { return }
            result.append((attributes["Id"] ?? "", attributes["Type"] ?? "", attributes["Target"] ?? ""))
        })
        return result
    }

    /// `<si>` strings, rich-text runs joined, phonetic runs left out.
    static func sharedStrings(_ data: Data) -> [String] {
        var strings: [String] = []
        var current = ""
        var inItem = false, inText = false, phonetic = 0
        XMLWalker.walk(data, start: { name, _ in
            switch name {
            case "si": inItem = true; current = ""
            case "rPh": phonetic += 1
            case "t": inText = inItem && phonetic == 0
            default: break
            }
        }, end: { name in
            switch name {
            case "si": strings.append(unescapeOOXML(current)); inItem = false
            case "rPh": phonetic -= 1
            case "t": inText = false
            default: break
            }
        }, text: { text in
            if inText { current += text }
        })
        return strings
    }

    /// Each cell style's number format (`cellXfs` order).
    static func numberFormats(_ data: Data) -> [SheetNumberFormat] {
        var custom: [Int: String] = [:]
        var formats: [SheetNumberFormat] = []
        var inCellXfs = false
        var ids: [Int] = []
        XMLWalker.walk(data, start: { name, attributes in
            switch name {
            case "numFmt":
                if let id = attributes["numFmtId"].flatMap(Int.init), let code = attributes["formatCode"] { custom[id] = code }
            case "cellXfs": inCellXfs = true
            case "xf" where inCellXfs: ids.append(attributes["numFmtId"].flatMap(Int.init) ?? 0)
            default: break
            }
        }, end: { name in
            if name == "cellXfs" { inCellXfs = false }
        })
        var cache: [Int: SheetNumberFormat] = [:]
        for id in ids {
            if let known = cache[id] { formats.append(known); continue }
            let format = SheetNumberFormat(code: custom[id] ?? SheetNumberFormat.builtIn[id] ?? "General", id: id)
            cache[id] = format
            formats.append(format)
        }
        return formats
    }

    /// `_x000D_`-style escapes OOXML uses for control characters.
    static func unescapeOOXML(_ text: String) -> String {
        guard text.contains("_x") else { return text }
        var out = ""
        var rest = Substring(text)
        while let range = rest.range(of: "_x") {
            out += rest[..<range.lowerBound]
            let after = rest[range.upperBound...]
            let hex = after.prefix(4)
            if hex.count == 4, after.dropFirst(4).first == "_", let value = UInt32(hex, radix: 16), let scalar = UnicodeScalar(value) {
                out.unicodeScalars.append(scalar)
                rest = after.dropFirst(5)
            } else {
                out += "_x"
                rest = after
            }
        }
        return out + rest
    }

    // MARK: Sheets

    /// The sheet's cells, read straight from the XML's bytes (sheets can be
    /// hundreds of megabytes; this is several times faster than `XMLParser`).
    /// Element prefixes (`x:c`) are ignored.
    static func parseSheet(_ data: Data, name: String, sharedStrings: [String], styles: [SheetNumberFormat], date1904: Bool) -> CellSheet {
        var rows: [(number: Int32, cells: [(column: Int, text: String, number: Double)])] = []
        var widths: [Int: Double] = [:]
        var columnCount = 0
        data.withUnsafeBytes { raw in
            guard let p = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let n = raw.count
            var scanner = XMLScanner(p: p, n: n)
            var rowNumber: Int32 = 0
            var rowCells: [(column: Int, text: String, number: Double)] = []
            var inRow = false
            // The cell being read.
            var cellColumn = -1, cellStyle = 0, cellType = ""
            var cellValue: String?
            var inlineText = ""
            var inInline = false, phonetic = false
            var nextColumn = 0
            func finishRow() {
                if !rowCells.isEmpty { rows.append((rowNumber, rowCells)) }
                rowCells = []
            }
            func finishCell() {
                defer { cellValue = nil; inlineText = ""; cellType = "" }
                let column = cellColumn
                nextColumn = column + 1
                var text = ""
                var number = Double.nan
                let format = cellStyle < styles.count ? styles[cellStyle] : SheetNumberFormat.general
                switch cellType {
                case "s":
                    if let index = cellValue.flatMap({ Int($0.trimmingCharacters(in: .whitespaces)) }), index >= 0, index < sharedStrings.count {
                        text = sharedStrings[index]
                    }
                case "inlineStr": text = unescapeOOXML(inlineText)
                case "b": text = cellValue?.trimmingCharacters(in: .whitespaces) == "1" ? "TRUE" : "FALSE"
                case "e", "str": text = unescapeOOXML(cellValue ?? "")
                case "d":
                    let value = cellValue ?? ""
                    if let date = isoDate(value) {
                        let serial = SheetNumberFormat.serial(from: date, date1904: date1904)
                        text = format.isDate ? format.format(serial, date1904: date1904) : value
                        number = serial
                    } else { text = value }
                default:
                    guard let value = cellValue, let parsed = Double(value.trimmingCharacters(in: .whitespaces)) else {
                        text = cellValue ?? ""
                        break
                    }
                    number = parsed
                    text = format.format(parsed, date1904: date1904)
                }
                guard cellValue != nil || cellType == "inlineStr", column >= 0, column < 16_384 else { return }
                if text.isEmpty && number.isNaN { return }
                rowCells.append((column, text, number))
                if column + 1 > columnCount { columnCount = column + 1 }
            }
            while let tag = scanner.nextTag() {
                if tag.isClosing {
                    switch tag.name {
                    case "row": finishRow(); inRow = false
                    case "c": finishCell()
                    case "is": inInline = false
                    case "rPh": phonetic = false
                    default: break
                    }
                    continue
                }
                switch tag.name {
                case "row":
                    if inRow { finishRow() }
                    inRow = true
                    if let r = scanner.attribute("r", in: tag), let value = Int32(r) { rowNumber = value } else { rowNumber += 1 }
                    nextColumn = 0
                    if tag.isEmpty { finishRow(); inRow = false }
                case "c":
                    cellColumn = scanner.attributeBytes("r", in: tag).flatMap { SpreadsheetFile.columnIndex(letters: $0) } ?? nextColumn
                    cellStyle = scanner.attribute("s", in: tag).flatMap(Int.init) ?? 0
                    cellType = scanner.attribute("t", in: tag) ?? ""
                    cellValue = nil
                    inlineText = ""
                    if tag.isEmpty { nextColumn = cellColumn + 1 }
                case "v":
                    if !tag.isEmpty { cellValue = XMLScanner.unescape(scanner.textUntilClose()) }
                    else { cellValue = "" }
                case "f":
                    if !tag.isEmpty { scanner.skipText() }
                case "is": inInline = true
                case "rPh": phonetic = true
                case "t":
                    if inInline, !phonetic, !tag.isEmpty { inlineText += XMLScanner.unescape(scanner.textUntilClose()) }
                case "col":
                    let width = scanner.attribute("width", in: tag).flatMap(Double.init)
                    if let width, let min = scanner.attribute("min", in: tag).flatMap(Int.init),
                       let max = scanner.attribute("max", in: tag).flatMap(Int.init), min >= 1, max >= min {
                        // Excel's width is in characters of the default font's digit.
                        for column in (min - 1)..<Swift.min(max, min + 255) { widths[column] = width * 7 + 5 }
                    }
                default: break
                }
            }
            if inRow { finishRow() }
        }
        let rowCount = rows.count
        var values = [String](repeating: "", count: rowCount * columnCount)
        var numbers = [Double](repeating: .nan, count: rowCount * columnCount)
        var rowNumbers: [Int32] = []
        rowNumbers.reserveCapacity(rowCount)
        for (position, row) in rows.enumerated() {
            rowNumbers.append(row.number)
            for cell in row.cells {
                values[position * columnCount + cell.column] = cell.text
                numbers[position * columnCount + cell.column] = cell.number
            }
        }
        return CellSheet(name: name, rowCount: rowCount, columnCount: columnCount, values: values, numbers: numbers,
                         rowNumbers: rowNumbers, widths: widths)
    }

    private static func isoDate(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(identifier: "UTC")
        for options: ISO8601DateFormatter.Options in [[.withInternetDateTime], [.withFullDate, .withTime, .withColonSeparatorInTime], [.withFullDate]] {
            formatter.formatOptions = options
            if let date = formatter.date(from: text) { return date }
        }
        return nil
    }
}

// MARK: - A byte-level XML scanner

/// Just enough XML for worksheet parts: tags with attributes, text until the
/// next tag, entities. Comments, processing instructions and CDATA are skipped.
struct XMLScanner {
    struct Tag {
        var name: String
        /// The tag's bytes, `<` to `>`.
        var range: Range<Int>
        var isClosing: Bool
        var isEmpty: Bool
    }

    let p: UnsafePointer<UInt8>
    let n: Int
    var i = 0

    init(p: UnsafePointer<UInt8>, n: Int) { self.p = p; self.n = n }

    /// The element's local name; the ones that matter come without allocating.
    private func name(_ start: Int, _ count: Int) -> String {
        let q = p + start
        switch count {
        case 1:
            switch q[0] {
            case 99: return "c"
            case 118: return "v"
            case 102: return "f"
            case 116: return "t"
            case 114: return "r"
            default: break
            }
        case 2 where q[0] == 105 && q[1] == 115: return "is"
        case 3:
            if q[0] == 114, q[1] == 111, q[2] == 119 { return "row" }
            if q[0] == 99, q[1] == 111, q[2] == 108 { return "col" }
            if q[0] == 114, q[1] == 80, q[2] == 104 { return "rPh" }
        default: break
        }
        return String(decoding: UnsafeBufferPointer(start: q, count: count), as: UTF8.self)
    }

    mutating func nextTag() -> Tag? {
        while i < n {
            guard p[i] == 60 else { i += 1; continue }
            let start = i
            // Comments, CDATA and declarations.
            if i + 1 < n, p[i + 1] == 33 || p[i + 1] == 63 {
                if i + 3 < n, p[i + 2] == 45, p[i + 3] == 45 {
                    i += 4
                    while i + 2 < n, !(p[i] == 45 && p[i + 1] == 45 && p[i + 2] == 62) { i += 1 }
                    i += 3
                } else {
                    while i < n, p[i] != 62 { i += 1 }
                    i += 1
                }
                _ = start
                continue
            }
            var j = i + 1
            let closing = j < n && p[j] == 47
            if closing { j += 1 }
            var nameStart = j
            while j < n, p[j] != 32, p[j] != 62, p[j] != 47, p[j] != 9, p[j] != 10, p[j] != 13 {
                if p[j] == 58 { nameStart = j + 1 }
                j += 1
            }
            let nameEnd = j
            // The tag's end, outside attribute quotes.
            var quote: UInt8 = 0
            while j < n {
                let byte = p[j]
                if quote != 0 { if byte == quote { quote = 0 } }
                else if byte == 34 || byte == 39 { quote = byte }
                else if byte == 62 { break }
                j += 1
            }
            let empty = j > 0 && p[j - 1] == 47
            i = min(j + 1, n)
            return Tag(name: name(nameStart, nameEnd - nameStart), range: start..<min(j + 1, n), isClosing: closing, isEmpty: empty)
        }
        return nil
    }

    /// An attribute's value bytes (local name match, any prefix).
    func attributeBytes(_ name: StaticString, in tag: Tag) -> UnsafeBufferPointer<UInt8>? {
        let wanted = UnsafeBufferPointer(start: name.utf8Start, count: name.utf8CodeUnitCount)
        var j = tag.range.lowerBound + 1
        let end = tag.range.upperBound
        // Past the element name.
        while j < end, p[j] != 32, p[j] != 9, p[j] != 10, p[j] != 13 { j += 1 }
        while j < end {
            while j < end, p[j] == 32 || p[j] == 9 || p[j] == 10 || p[j] == 13 { j += 1 }
            var nameStart = j
            while j < end, p[j] != 61, p[j] != 32, p[j] != 62, p[j] != 47 {
                if p[j] == 58 { nameStart = j + 1 }
                j += 1
            }
            let nameEnd = j
            while j < end, p[j] == 32 { j += 1 }
            guard j < end, p[j] == 61 else { j += 1; continue }
            j += 1
            while j < end, p[j] == 32 { j += 1 }
            guard j < end, p[j] == 34 || p[j] == 39 else { continue }
            let quote = p[j]
            j += 1
            let valueStart = j
            while j < end, p[j] != quote { j += 1 }
            let valueEnd = j
            j += 1
            if nameEnd - nameStart == wanted.count, memcmp(p + nameStart, wanted.baseAddress!, wanted.count) == 0 {
                return UnsafeBufferPointer(start: p + valueStart, count: valueEnd - valueStart)
            }
        }
        return nil
    }

    func attribute(_ name: StaticString, in tag: Tag) -> String? {
        attributeBytes(name, in: tag).map { XMLScanner.unescape(String(decoding: $0, as: UTF8.self)) }
    }

    /// The text from here to the next tag (which is left to `nextTag`).
    mutating func textUntilClose() -> String {
        let start = i
        while i < n, p[i] != 60 { i += 1 }
        // CDATA: its contents, verbatim.
        if i + 8 < n, p[i + 1] == 33, p[i + 2] == 91 {
            let contentStart = i + 9
            var j = contentStart
            while j + 2 < n, !(p[j] == 93 && p[j + 1] == 93 && p[j + 2] == 62) { j += 1 }
            let text = String(decoding: UnsafeBufferPointer(start: p + contentStart, count: max(0, j - contentStart)), as: UTF8.self)
            i = min(j + 3, n)
            return String(decoding: UnsafeBufferPointer(start: p + start, count: contentStart - 9 - start), as: UTF8.self) + text
        }
        return String(decoding: UnsafeBufferPointer(start: p + start, count: i - start), as: UTF8.self)
    }

    /// Skips an element's text (a formula).
    mutating func skipText() {
        while i < n, p[i] != 60 { i += 1 }
    }

    static func unescape(_ text: String) -> String {
        guard text.contains("&") else { return text }
        var out = ""
        var rest = Substring(text)
        while let amp = rest.firstIndex(of: "&") {
            out += rest[..<amp]
            guard let semi = rest[amp...].firstIndex(of: ";"), rest.distance(from: amp, to: semi) <= 10 else {
                out += "&"; rest = rest[rest.index(after: amp)...]; continue
            }
            let entity = rest[rest.index(after: amp)..<semi]
            switch entity {
            case "amp": out += "&"
            case "lt": out += "<"
            case "gt": out += ">"
            case "quot": out += "\""
            case "apos": out += "'"
            default:
                if entity.hasPrefix("#x") || entity.hasPrefix("#X"), let value = UInt32(entity.dropFirst(2), radix: 16), let scalar = UnicodeScalar(value) {
                    out.unicodeScalars.append(scalar)
                } else if entity.hasPrefix("#"), let value = UInt32(entity.dropFirst()), let scalar = UnicodeScalar(value) {
                    out.unicodeScalars.append(scalar)
                } else {
                    out += "&" + entity + ";"
                }
            }
            rest = rest[rest.index(after: semi)...]
        }
        return out + rest
    }
}

/// `XMLParser` for the workbook's small parts, local names only.
final class XMLWalker: NSObject, XMLParserDelegate {
    private let start: (String, [String: String]) -> Void
    private let end: (String) -> Void
    private let text: (String) -> Void

    private init(start: @escaping (String, [String: String]) -> Void, end: @escaping (String) -> Void, text: @escaping (String) -> Void) {
        self.start = start; self.end = end; self.text = text
    }

    static func walk(_ data: Data, start: @escaping (String, [String: String]) -> Void,
                     end: @escaping (String) -> Void = { _ in }, text: @escaping (String) -> Void = { _ in }) {
        let parser = XMLParser(data: data)
        let walker = XMLWalker(start: start, end: end, text: text)
        parser.delegate = walker
        parser.parse()
    }

    private static func local(_ name: String) -> String {
        name.firstIndex(of: ":").map { String(name[name.index(after: $0)...]) } ?? name
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
        var local: [String: String] = [:]
        for (key, value) in attributes {
            // Keep `r:id` as written (and by local name too).
            local[key] = value
            if key != "r:id" { local[Self.local(key)] = value }
        }
        start(Self.local(elementName), local)
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
        end(Self.local(elementName))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) { text(string) }
}

// MARK: - Number formats

/// An Excel number format (`0.00`, `#,##0`, `0%`, `$#,##0.00`, `yyyy-mm-dd`,
/// `h:mm AM/PM`, `[$€-407]#,##0.00`, …) applied to a cell's value: enough of
/// Excel's language for dates, times, percentages, currency, grouping,
/// decimals and scientific notation. Fractions and conditions fall back to
/// General.
struct SheetNumberFormat: Equatable {
    let code: String
    let isDate: Bool
    private let sections: [String]

    static let general = SheetNumberFormat(code: "General", id: 0)

    /// Excel's built-in formats (ids without a `numFmt` of their own).
    static let builtIn: [Int: String] = [
        0: "General", 1: "0", 2: "0.00", 3: "#,##0", 4: "#,##0.00",
        5: "$#,##0_);($#,##0)", 6: "$#,##0_);[Red]($#,##0)", 7: "$#,##0.00_);($#,##0.00)", 8: "$#,##0.00_);[Red]($#,##0.00)",
        9: "0%", 10: "0.00%", 11: "0.00E+00", 12: "# ?/?", 13: "# ??/??",
        14: "m/d/yyyy", 15: "d-mmm-yy", 16: "d-mmm", 17: "mmm-yy", 18: "h:mm AM/PM", 19: "h:mm:ss AM/PM",
        20: "h:mm", 21: "h:mm:ss", 22: "m/d/yyyy h:mm",
        37: "#,##0 ;(#,##0)", 38: "#,##0 ;[Red](#,##0)", 39: "#,##0.00;(#,##0.00)", 40: "#,##0.00;[Red](#,##0.00)",
        41: "#,##0", 42: "$#,##0", 43: "#,##0.00", 44: "$#,##0.00",
        45: "mm:ss", 46: "[h]:mm:ss", 47: "mm:ss.0", 48: "##0.0E+0", 49: "@",
    ]

    init(code: String, id: Int = -1) {
        self.code = code
        sections = Self.split(code)
        // Built-in date ids, or date tokens in the first section.
        isDate = (14...22).contains(id) || (45...47).contains(id) || Self.hasDateTokens(sections.first ?? code)
    }

    // MARK: Applying

    func format(_ value: Double, date1904: Bool) -> String {
        guard value.isFinite else { return String(value) }
        var section = sections.first ?? "General"
        var number = value
        var signHandled = false
        if value < 0, sections.count >= 2 { section = sections[1]; number = -value; signHandled = true }
        else if value == 0, sections.count >= 3 { section = sections[2] }
        let tokens = Self.tokens(section)
        if tokens.contains(where: { if case .date = $0 { return true }; return false }) {
            return Self.formatDate(value, tokens: tokens, date1904: date1904)
        }
        let placeholders = tokens.compactMap { token -> String? in if case .number(let text) = token { return text }; return nil }.joined()
        if placeholders.isEmpty {
            // General, text (@) or only literals.
            guard tokens.contains(where: { if case .date = $0 { return false }; return true }) else { return Self.general(value) }
            return tokens.map { token -> String in
                switch token {
                case .literal(let text): text
                case .general: Self.general(number)
                default: ""
                }
            }.joined().trimmingCharacters(in: .whitespaces)
        }
        if placeholders.contains("/") { return Self.general(value) }
        // The number: everything between the first and last placeholder.
        var prefix = "", suffix = ""
        var seenNumber = false
        for token in tokens {
            switch token {
            case .number: seenNumber = true
            case .literal(let text): if seenNumber { suffix += text } else { prefix += text }
            default: break
            }
        }
        var scaled = number
        let percents = placeholders.filter { $0 == "%" }.count
        for _ in 0..<percents { scaled *= 100 }
        let core = placeholders.replacingOccurrences(of: "%", with: "")
        var body: String
        if let e = core.firstIndex(where: { $0 == "E" || $0 == "e" }) {
            let mantissa = String(core[..<e])
            let decimals = mantissa.split(separator: ".", omittingEmptySubsequences: false).dropFirst().first.map { $0.filter { "0#?".contains($0) }.count } ?? 0
            let exponentDigits = max(1, core[core.index(after: e)...].filter { $0 == "0" }.count)
            body = Self.scientific(abs(scaled), decimals: decimals, exponentDigits: exponentDigits)
        } else {
            let parts = core.split(separator: ".", omittingEmptySubsequences: false)
            let integerPattern = String(parts.first ?? "")
            let decimalPattern = parts.count > 1 ? String(parts[1]) : ""
            let decimals = decimalPattern.filter { "0#?".contains($0) }.count
            let required = decimalPattern.filter { $0 == "0" }.count
            let grouping = integerPattern.contains(",")
            let minimumInteger = integerPattern.filter { $0 == "0" }.count
            body = Self.fixed(abs(scaled), decimals: decimals, requiredDecimals: required, grouping: grouping, minimumInteger: minimumInteger)
        }
        let negative = !signHandled && scaled < 0 && Double(body.filter { $0.isNumber }) != 0
        return ((negative ? "-" : "") + prefix + body + String(repeating: "%", count: percents) + suffix).trimmingCharacters(in: .whitespaces)
    }

    static func general(_ value: Double) -> String {
        if value == value.rounded(), abs(value) < 1e11 { return String(Int64(value)) }
        let magnitude = abs(value)
        if magnitude >= 1e11 || magnitude < 1e-9 {
            return scientific(value, decimals: 5, exponentDigits: 2).replacingOccurrences(of: #"\.?0+E"#, with: "E", options: .regularExpression)
        }
        var text = String(format: "%.10g", value)
        if text.contains("."), !text.contains("e") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    private static func scientific(_ value: Double, decimals: Int, exponentDigits: Int) -> String {
        let text = String(format: "%.\(decimals)E", value)
        guard let e = text.firstIndex(of: "E") else { return text }
        let mantissa = text[..<e]
        var exponent = String(text[text.index(after: e)...])
        let sign = exponent.first == "-" ? "-" : "+"
        exponent = String(exponent.drop { $0 == "+" || $0 == "-" })
        while exponent.count > exponentDigits, exponent.first == "0" { exponent.removeFirst() }
        while exponent.count < exponentDigits { exponent = "0" + exponent }
        return "\(mantissa)E\(sign)\(exponent)"
    }

    private static func fixed(_ value: Double, decimals: Int, requiredDecimals: Int, grouping: Bool, minimumInteger: Int) -> String {
        var text = String(format: "%.\(decimals)f", value)
        var fraction = ""
        if let point = text.firstIndex(of: ".") {
            fraction = String(text[text.index(after: point)...])
            text = String(text[..<point])
            // Optional decimal places (#) drop their trailing zeros.
            while fraction.count > requiredDecimals, fraction.hasSuffix("0") { fraction.removeLast() }
        }
        if text == "0", minimumInteger == 0 { text = "" }
        while text.count < minimumInteger { text = "0" + text }
        if grouping, text.count > 3 {
            var grouped = ""
            for (offset, character) in text.enumerated() {
                if offset > 0, (text.count - offset) % 3 == 0 { grouped += "," }
                grouped.append(character)
            }
            text = grouped
        }
        if text.isEmpty, fraction.isEmpty { text = "0" }
        return fraction.isEmpty ? text : text + "." + fraction
    }

    // MARK: Dates

    /// The serial day number Excel stores for `date` (days since 1899-12-30, or 1904-01-01).
    static func serial(from date: Date, date1904: Bool) -> Double {
        let base = date1904 ? -2_082_844_800.0 : -2_209_161_600.0
        return (date.timeIntervalSince1970 - base) / 86_400
    }

    static func date(fromSerial serial: Double, date1904: Bool) -> Date {
        // 1900 system: serials before March 1900 count Excel's phantom 29 February.
        var days = serial
        if !date1904, days < 61 { days += 1 }
        let base = date1904 ? -2_082_844_800.0 : -2_209_161_600.0
        return Date(timeIntervalSince1970: base + (days * 86_400).rounded() )
    }

    private static let monthNames = ["January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November", "December"]
    private static let dayNames = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"]

    private static func formatDate(_ serial: Double, tokens: [Token], date1904: Bool) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let date = Self.date(fromSerial: serial, date1904: date1904)
        let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday, .nanosecond], from: date)
        let twelveHour = tokens.contains { if case .date(let text) = $0 { return text.uppercased() == "AM/PM" || text.uppercased() == "A/P" }; return false }
        var out = ""
        let hour = parts.hour ?? 0
        for token in tokens {
            switch token {
            case .literal(let text): out += text
            case .general, .number: break
            case .date(let text):
                let lower = text.lowercased()
                func pad(_ value: Int, _ width: Int) -> String { String(repeating: "0", count: max(0, width - String(value).count)) + String(value) }
                switch lower {
                case "yyyy", "yyy": out += String(parts.year ?? 0)
                case "yy", "y": out += pad((parts.year ?? 0) % 100, 2)
                case "mmmmm": out += String(monthNames[(parts.month ?? 1) - 1].prefix(1))
                case "mmmm": out += monthNames[(parts.month ?? 1) - 1]
                case "mmm": out += String(monthNames[(parts.month ?? 1) - 1].prefix(3))
                case "mm": out += pad(parts.month ?? 1, 2)
                case "m": out += String(parts.month ?? 1)
                case "dddd": out += dayNames[(parts.weekday ?? 1) - 1]
                case "ddd": out += String(dayNames[(parts.weekday ?? 1) - 1].prefix(3))
                case "dd": out += pad(parts.day ?? 1, 2)
                case "d": out += String(parts.day ?? 1)
                case "hh": out += pad(twelveHour ? (hour % 12 == 0 ? 12 : hour % 12) : hour, 2)
                case "h": out += String(twelveHour ? (hour % 12 == 0 ? 12 : hour % 12) : hour)
                case "[h]", "[hh]": out += String(Int(serial * 24))
                case "[m]", "[mm]": out += String(Int(serial * 1440))
                case "[s]", "[ss]": out += String(Int((serial * 86_400).rounded()))
                case "min": out += pad(parts.minute ?? 0, 2)
                case "mi": out += String(parts.minute ?? 0)
                case "ss": out += pad(parts.second ?? 0, 2)
                case "s": out += String(parts.second ?? 0)
                case "am/pm": out += hour < 12 ? "AM" : "PM"
                case "a/p": out += hour < 12 ? "A" : "P"
                default:
                    if lower.hasPrefix(".") {
                        let digits = lower.count - 1
                        let fraction = Double(parts.nanosecond ?? 0) / 1e9
                        out += "." + String(String(format: "%.\(digits)f", fraction).dropFirst(2))
                    }
                }
            }
        }
        return out
    }

    // MARK: Parsing the format

    enum Token: Equatable {
        case literal(String)
        /// Placeholders and the characters between them: `#,##0.00`, `%`, `E+`.
        case number(String)
        case date(String)
        case general
    }

    /// Sections split at `;` outside quotes and brackets.
    private static func split(_ code: String) -> [String] {
        var sections: [String] = []
        var current = ""
        var inQuote = false, inBracket = false, escaped = false
        for character in code {
            if escaped { current.append(character); escaped = false; continue }
            switch character {
            case "\\": escaped = true; current.append(character)
            case "\"": inQuote.toggle(); current.append(character)
            case "[" where !inQuote: inBracket = true; current.append(character)
            case "]" where !inQuote: inBracket = false; current.append(character)
            case ";" where !inQuote && !inBracket: sections.append(current); current = ""
            default: current.append(character)
            }
        }
        sections.append(current)
        return sections
    }

    private static func hasDateTokens(_ section: String) -> Bool {
        tokens(section).contains { if case .date = $0 { return true }; return false }
    }

    static func tokens(_ section: String) -> [Token] {
        var tokens: [Token] = []
        let characters = Array(section)
        var index = 0
        func appendLiteral(_ text: String) {
            if case .literal(let previous)? = tokens.last { tokens[tokens.count - 1] = .literal(previous + text) } else { tokens.append(.literal(text)) }
        }
        func appendNumber(_ text: String) {
            if case .number(let previous)? = tokens.last { tokens[tokens.count - 1] = .number(previous + text) } else { tokens.append(.number(text)) }
        }
        while index < characters.count {
            let character = characters[index]
            let lower = Character(character.lowercased())
            switch character {
            case "\"":
                var text = ""
                index += 1
                while index < characters.count, characters[index] != "\"" { text.append(characters[index]); index += 1 }
                index += 1
                appendLiteral(text)
                continue
            case "\\":
                if index + 1 < characters.count { appendLiteral(String(characters[index + 1])) }
                index += 2
                continue
            case "_":
                appendLiteral(" ")
                index += 2
                continue
            case "*":
                index += 2
                continue
            case "[":
                var text = ""
                index += 1
                while index < characters.count, characters[index] != "]" { text.append(characters[index]); index += 1 }
                index += 1
                let lowerText = text.lowercased()
                if text.hasPrefix("$") {
                    // [$€-407]: the currency symbol, before the locale code.
                    let symbol = text.dropFirst().split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
                    if !symbol.isEmpty { appendLiteral(symbol) }
                } else if ["h", "hh", "m", "mm", "s", "ss"].contains(lowerText) {
                    tokens.append(.date("[" + lowerText + "]"))
                }
                // Colors and conditions are dropped.
                continue
            case "@":
                tokens.append(.general)
                index += 1
                continue
            default: break
            }
            if section.lowercased().hasPrefix("general", at: index, in: characters) {
                tokens.append(.general)
                index += 7
                continue
            }
            if lower == "a", let ampm = ["AM/PM", "A/P"].first(where: { section.uppercased().hasPrefix($0, at: index, in: characters) }) {
                tokens.append(.date(ampm))
                index += ampm.count
                continue
            }
            if "ymdhs".contains(lower) {
                var run = String(lower)
                var next = index + 1
                while next < characters.count, Character(characters[next].lowercased()) == lower { run.append(lower); next += 1 }
                tokens.append(.date(run))
                index = next
                continue
            }
            if character == ".", case .date(let previous)? = tokens.last, previous.hasPrefix("s") {
                // Fractional seconds: ss.00
                var run = "."
                var next = index + 1
                while next < characters.count, characters[next] == "0" { run.append("0"); next += 1 }
                tokens.append(.date(run))
                index = next
                continue
            }
            if "0#?".contains(character) || ((character == "," || character == ".") && tokens.last.map({ if case .number = $0 { return true }; return false }) == true)
                || (character == "." && index + 1 < characters.count && "0#?".contains(characters[index + 1])) {
                appendNumber(String(character))
                index += 1
                continue
            }
            if (character == "E" || character == "e"), index + 1 < characters.count, characters[index + 1] == "+" || characters[index + 1] == "-",
               case .number? = tokens.last {
                appendNumber(String(character) + String(characters[index + 1]))
                index += 2
                continue
            }
            if character == "%" { appendNumber("%"); index += 1; continue }
            if character == "/", case .number? = tokens.last { appendNumber("/"); index += 1; continue }
            appendLiteral(String(character))
            index += 1
        }
        // m is minutes after an hour or before seconds.
        let dateIndexes = tokens.indices.filter { if case .date = tokens[$0] { return true }; return false }
        for (position, tokenIndex) in dateIndexes.enumerated() {
            guard case .date(let text) = tokens[tokenIndex], text == "m" || text == "mm" else { continue }
            let previous = position > 0 ? tokens[dateIndexes[position - 1]] : nil
            let next = position + 1 < dateIndexes.count ? tokens[dateIndexes[position + 1]] : nil
            let afterHour: Bool = { if case .date(let p)? = previous { return p.hasPrefix("h") || p.hasPrefix("[h") }; return false }()
            let beforeSecond: Bool = { if case .date(let n)? = next { return n.hasPrefix("s") || n.hasPrefix("[s") }; return false }()
            if afterHour || beforeSecond { tokens[tokenIndex] = .date(text == "mm" ? "min" : "mi") }
        }
        // A stray "E" or letters that aren't date codes stay literal (handled above);
        // a lone "," with no number is literal.
        return tokens.map { token in
            if case .number(let text) = token, !text.contains(where: { "0#?".contains($0) }), text != "%" { return .literal(text) }
            return token
        }
    }
}

private extension String {
    /// Whether `prefix` appears at character `index` (of `characters`, this string's characters).
    func hasPrefix(_ prefix: String, at index: Int, in characters: [Character]) -> Bool {
        let wanted = Array(prefix)
        guard index + wanted.count <= characters.count else { return false }
        let mine = Array(self)
        guard mine.count == characters.count else {
            return zip(characters[index..<(index + wanted.count)], wanted).allSatisfy { String($0).lowercased() == String($1).lowercased() }
        }
        return Array(mine[index..<(index + wanted.count)]) == wanted
    }
}
