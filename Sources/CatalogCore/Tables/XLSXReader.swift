import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// Excel workbooks (.xlsx, .xlsm), read-only: the sheet list, shared and
/// inline strings, numbers, booleans, errors, and dates (by the cell's
/// number format, 1900 or 1904 based). Each cell shows the value Excel
/// last calculated; formulas aren't evaluated, styles and merged cells
/// aren't drawn.
public struct XLSXReader: Sendable {
    public struct Sheet: Equatable, Sendable {
        public var name: String
        /// The worksheet's path inside the archive.
        public var path: String
    }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case notAWorkbook
        case damaged(String)

        public var description: String {
            switch self {
            case .notAWorkbook: "This isn’t an Excel workbook (.xlsx)."
            case .damaged(let why): "The workbook can’t be read: \(why)."
            }
        }
    }

    public let sheets: [Sheet]
    private let archive: ZipArchive
    private let sharedStrings: [String]
    /// Each cell style's number format id, by style index.
    private let styleFormats: [Int]
    /// Custom number formats by id.
    private let customFormats: [Int: String]
    private let date1904: Bool

    public init(url: URL) throws {
        try self.init(data: Data(contentsOf: url, options: .mappedIfSafe))
    }

    public init(data: Data) throws {
        guard let archive = try? ZipArchive(data: data), archive.contains("xl/workbook.xml") else { throw Failure.notAWorkbook }
        self.archive = archive
        let workbook = XMLScan(try archive.data(for: "xl/workbook.xml"))
        var date1904 = false
        var listed: [(name: String, rid: String)] = []
        workbook.run { name, attributes in
            switch name {
            case "workbookPr":
                let value = attributes["date1904"]
                date1904 = value == "1" || value == "true"
            case "sheet":
                if let sheetName = attributes["name"], let rid = attributes["r:id"] ?? attributes.first(where: { $0.key.hasSuffix(":id") })?.value {
                    listed.append((sheetName, rid))
                }
            default: break
            }
        }
        self.date1904 = date1904
        var targets: [String: String] = [:]
        if let rels = try? archive.data(for: "xl/_rels/workbook.xml.rels") {
            XMLScan(rels).run { name, attributes in
                guard name == "Relationship", let id = attributes["Id"], let target = attributes["Target"] else { return }
                targets[id] = target.hasPrefix("/") ? String(target.dropFirst()) : "xl/" + target
            }
        }
        sheets = listed.enumerated().compactMap { index, sheet in
            let path = targets[sheet.rid] ?? "xl/worksheets/sheet\(index + 1).xml"
            return archive.contains(path) ? Sheet(name: sheet.name, path: path) : nil
        }
        sharedStrings = (try? archive.data(for: "xl/sharedStrings.xml")).map(Self.strings) ?? []
        var formats: [Int] = []
        var custom: [Int: String] = [:]
        if let styles = try? archive.data(for: "xl/styles.xml") {
            var inCellXfs = false
            XMLScan(styles).run(start: { name, attributes in
                switch name {
                case "numFmt":
                    if let id = attributes["numFmtId"].flatMap(Int.init), let code = attributes["formatCode"] { custom[id] = code }
                case "cellXfs": inCellXfs = true
                case "xf" where inCellXfs: formats.append(attributes["numFmtId"].flatMap(Int.init) ?? 0)
                default: break
                }
            }, end: { name in if name == "cellXfs" { inCellXfs = false } })
        }
        styleFormats = formats
        customFormats = custom
    }

    /// A sheet's cells, as displayed text, up to `maxRows` rows.
    public func grid(_ sheet: Sheet, maxRows: Int = 1_000_000) throws -> TableGrid {
        let xml = try archive.data(for: sheet.path)
        let parser = SheetParser(reader: self, maxRows: maxRows)
        let scan = XMLParser(data: xml)
        scan.delegate = parser
        scan.shouldProcessNamespaces = false
        if !scan.parse(), !parser.stopped {
            throw Failure.damaged(scan.parserError?.localizedDescription ?? "a sheet is malformed")
        }
        return TableGrid(rows: parser.rows, truncated: parser.stopped)
    }

    // MARK: Values

    fileprivate func display(raw: String, type: String?, style: Int?) -> String {
        switch type {
        case "s":
            guard let index = Int(raw), sharedStrings.indices.contains(index) else { return "" }
            return sharedStrings[index]
        case "b": return raw == "1" ? "TRUE" : "FALSE"
        case "str", "inlineStr", "e": return raw
        default:
            guard let number = Double(raw) else { return raw }
            let format = style.flatMap { styleFormats.indices.contains($0) ? styleFormats[$0] : nil } ?? 0
            return Self.format(number, formatID: format, code: customFormats[format], date1904: date1904)
        }
    }

    /// A number as a spreadsheet would roughly show it: dates and times by
    /// their format, percentages, otherwise the shortest exact form.
    public static func format(_ number: Double, formatID: Int, code: String? = nil, date1904: Bool = false) -> String {
        switch kind(formatID: formatID, code: code) {
        case .date(let hasDate, let hasTime):
            guard number.isFinite, number > -1, number < 2_958_466 else { return plain(number) }
            // 1904-01-01 or 1899-12-30 (UTC); before 1900-03-01 a day
            // later, as Excel counts a 29 February 1900 that never was.
            var epoch = date1904 ? -2_082_844_800.0 : -2_209_161_600.0
            if !date1904, number < 60 { epoch += 86_400 }
            let seconds = (epoch + number * 86_400).rounded()
            let date = Date(timeIntervalSince1970: seconds)
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = TimeZone(identifier: "UTC")!
            let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
            let day = String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
            let time = (c.second ?? 0) == 0 ? String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
                : String(format: "%02d:%02d:%02d", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
            if hasDate && hasTime { return day + " " + time }
            return hasTime ? time : day
        case .percent(let decimals):
            return String(format: "%.\(decimals)f%%", number * 100)
        case .general:
            return plain(number)
        }
    }

    enum NumberKind: Equatable { case general, date(date: Bool, time: Bool), percent(Int) }

    static func kind(formatID: Int, code: String?) -> NumberKind {
        switch formatID {
        case 14...17, 22, 27...36, 50...58: return .date(date: true, time: formatID == 22)
        case 18...21, 45...47: return .date(date: false, time: true)
        case 9: return .percent(0)
        case 10: return .percent(2)
        default: break
        }
        guard let code, !code.isEmpty else { return .general }
        // Look at the format's letters outside quotes, escapes and [colors].
        var letters = ""
        var inQuotes = false, inBrackets = false, escaped = false
        for character in code.lowercased() {
            if escaped { escaped = false; continue }
            switch character {
            case "\\": escaped = true
            case "\"": inQuotes.toggle()
            case "[" where !inQuotes: inBrackets = true
            case "]" where !inQuotes: inBrackets = false
            default: if !inQuotes, !inBrackets { letters.append(character) }
            }
        }
        // Only the first section (positive numbers) matters.
        let first = letters.split(separator: ";", omittingEmptySubsequences: false).first.map(String.init) ?? letters
        let hasDate = first.contains("y") || first.contains("d") || (first.contains("m") && !first.contains("h") && !first.contains("s"))
        let hasTime = first.contains("h") || first.contains("s")
        if hasDate || hasTime { return .date(date: hasDate, time: hasTime) }
        if first.contains("%") {
            let decimals = first.split(separator: ".").dropFirst().first.map { $0.filter { $0 == "0" }.count } ?? 0
            return .percent(decimals)
        }
        return .general
    }

    /// 3 → "3", 4.5 → "4.5", 0.1 + 0.2 → "0.3" (15 significant digits, as
    /// Excel keeps), 1e20 → "1E+20".
    static func plain(_ number: Double) -> String {
        if number == number.rounded(), abs(number) < 1e15 { return String(Int64(number)) }
        var text = String(format: "%.15g", number)
        if text.contains("e") {
            text = text.replacingOccurrences(of: "e", with: "E")
            return text
        }
        return text
    }

    // MARK: Strings

    /// The shared string table: each `<si>`'s text (rich-text runs joined,
    /// phonetic hints skipped).
    static func strings(_ data: Data) -> [String] {
        final class Collector: NSObject, XMLParserDelegate {
            var strings: [String] = []
            var current = ""
            var inItem = false, inText = false, phonetic = 0
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
                switch localName(name) {
                case "si": inItem = true; current = ""
                case "rPh": phonetic += 1
                case "t": inText = inItem && phonetic == 0
                default: break
                }
            }
            func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
                switch localName(name) {
                case "si": strings.append(current); inItem = false
                case "rPh": phonetic -= 1
                case "t": inText = false
                default: break
                }
            }
            func parser(_ parser: XMLParser, foundCharacters string: String) {
                if inText { current += string }
            }
        }
        let collector = Collector()
        let parser = XMLParser(data: data)
        parser.delegate = collector
        parser.parse()
        return collector.strings
    }

    /// A worksheet's `<row>`s and `<c>`ells into rows of text, placing each
    /// cell by its reference (gaps stay empty).
    private final class SheetParser: NSObject, XMLParserDelegate {
        let reader: XLSXReader
        let maxRows: Int
        var rows: [[String]] = []
        var stopped = false
        private var row: [String] = []
        private var rowIndex = -1
        private var column = 0
        private var cellType: String?
        private var cellStyle: Int?
        private var value = ""
        private var collecting = false
        private var inInline = false
        private var hasValue = false

        init(reader: XLSXReader, maxRows: Int) {
            self.reader = reader
            self.maxRows = maxRows
        }

        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
            switch localName(name) {
            case "row":
                let number = attributes["r"].flatMap(Int.init).map { $0 - 1 } ?? rowIndex + 1
                rowIndex = max(number, rowIndex + 1)
                if rowIndex >= maxRows { stopped = true; parser.abortParsing(); return }
                // Empty rows before this one.
                while rows.count < rowIndex { rows.append([]) }
                row = []
                column = 0
            case "c":
                if let reference = attributes["r"], let index = TableGrid.columnIndex(Substring(reference)) { column = index }
                cellType = attributes["t"]
                cellStyle = attributes["s"].flatMap(Int.init)
                value = ""
                hasValue = false
            case "v":
                collecting = true
                hasValue = true
            case "is":
                inInline = true
                hasValue = true
            case "t" where inInline:
                collecting = true
            case "rPh":
                collecting = false
            default: break
            }
        }

        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            switch localName(name) {
            case "v", "t": collecting = false
            case "is": inInline = false
            case "c":
                if hasValue {
                    let text = reader.display(raw: value, type: cellType == "inlineStr" ? "inlineStr" : cellType, style: cellStyle)
                    if !text.isEmpty {
                        while row.count < column { row.append("") }
                        if row.count == column { row.append(text) } else { row[column] = text }
                    }
                }
                column += 1
            case "row":
                rows.append(row)
                row = []
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if collecting { value += string }
        }
    }
}

/// A minimal SAX walk for small XML parts (workbook, relationships, styles).
private struct XMLScan {
    let data: Data
    init(_ data: Data) { self.data = data }

    func run(_ start: @escaping (String, [String: String]) -> Void) {
        run(start: start, end: { _ in })
    }

    func run(start: @escaping (String, [String: String]) -> Void, end: @escaping (String) -> Void) {
        final class Delegate: NSObject, XMLParserDelegate {
            let start: (String, [String: String]) -> Void
            let end: (String) -> Void
            init(start: @escaping (String, [String: String]) -> Void, end: @escaping (String) -> Void) {
                self.start = start
                self.end = end
            }
            func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String] = [:]) {
                // Prefixed elements (x:sheet) match by their local name.
                start(localName(name), attributes)
            }
            func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
                end(localName(name))
            }
        }
        let delegate = Delegate(start: start, end: end)
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
    }
}

/// An element's name without its namespace prefix (`x:row` → `row`).
private func localName(_ name: String) -> String {
    guard let colon = name.lastIndex(of: ":") else { return name }
    return String(name[name.index(after: colon)...])
}
