import Compression
import Foundation

/// Spreadsheet fixtures written on the fly (nothing binary is committed):
/// an Excel workbook written by hand as Excel lays one out (a zip of
/// SpreadsheetML, its parts deflated), and large generated CSV files.
enum SpreadsheetFixtures {

    /// A two-sheet workbook (plus a chart sheet, which has no cells):
    ///
    /// "Sales" — shared strings (one with `&`, one rich text with a phonetic
    /// run), a date (yyyy-mm-dd), euro currency, a percentage, grouping, a
    /// built-in short date, a cached formula value, an error, a boolean, a
    /// time, a literal-prefixed number, scientific notation, an inline string,
    /// a formula string, a gap row (4) and a sparse column (H), and widths.
    /// "Notes" — written with an `x:` prefix on every element, as some
    /// generators do, holding an inline string with an entity and a negative.
    @discardableResult
    static func xlsx(at url: URL, deflate: Bool = true, date1904: Bool = false) -> URL {
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>\
        <Override PartName="/xl/worksheets/sheet1.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
        <Override PartName="/xl/worksheets/sheet2.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>\
        </Types>
        """
        let rels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>\
        </Relationships>
        """
        let workbook = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">\
        <workbookPr\(date1904 ? " date1904=\"1\"" : "")/><sheets>\
        <sheet name="Sales" sheetId="1" r:id="rId1"/><sheet name="Notes" sheetId="2" r:id="rId2"/>\
        <sheet name="Chart" sheetId="3" r:id="rId3"/><sheet name="Hidden" sheetId="4" state="hidden" r:id="rId6"/></sheets></workbook>
        """
        let workbookRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>\
        <Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="/xl/worksheets/sheet2.xml"/>\
        <Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/chartsheet" Target="chartsheets/sheet1.xml"/>\
        <Relationship Id="rId4" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>\
        <Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>\
        <Relationship Id="rId6" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet3.xml"/>\
        </Relationships>
        """
        let styles = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><numFmts count="4">\
        <numFmt numFmtId="164" formatCode="yyyy\\-mm\\-dd"/><numFmt numFmtId="165" formatCode="[$€-407]#,##0.00"/>\
        <numFmt numFmtId="166" formatCode="0.0%"/><numFmt numFmtId="167" formatCode="&quot;Total: &quot;#,##0"/></numFmts>\
        <cellStyleXfs count="1"><xf numFmtId="0"/></cellStyleXfs><cellXfs count="11">\
        <xf numFmtId="0"/><xf numFmtId="164" applyNumberFormat="1"/><xf numFmtId="165"/><xf numFmtId="166"/><xf numFmtId="4"/>\
        <xf numFmtId="14"/><xf numFmtId="20"/><xf numFmtId="167"/><xf numFmtId="10"/><xf numFmtId="11"/><xf numFmtId="3"/>\
        </cellXfs></styleSheet>
        """
        let shared = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="9" uniqueCount="9">\
        <si><t>Region</t></si><si><t>Date</t></si><si><t>Revenue</t></si><si><t>Share</t></si><si><t>Count</t></si>\
        <si><t>North</t></si><si><t>South &amp; East</t></si>\
        <si><r><rPr><b/></rPr><t xml:space="preserve">Rich </t></r><r><t>text</t></r><rPh sb="0" eb="1"><t>ignored</t></rPh></si>\
        <si><t>Line_x000A_break</t></si></sst>
        """
        let sheet1 = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><dimension ref="A1:H6"/>\
        <cols><col min="1" max="1" width="20" customWidth="1"/><col min="3" max="4" width="12.5" customWidth="1"/></cols><sheetData>\
        <row r="1" spans="1:6"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c><c r="C1" t="s"><v>2</v></c><c r="D1" t="s"><v>3</v></c>\
        <c r="E1" t="s"><v>4</v></c><c r="F1" t="inlineStr"><is><t>Note</t></is></c></row>\
        <row r="2"><c r="A2" t="s"><v>5</v></c><c r="B2" s="1"><v>45658</v></c><c r="C2" s="2"><v>1234.5</v></c><c r="D2" s="3"><v>0.125</v></c>\
        <c r="E2" s="10"><v>1234567</v></c><c r="F2" t="b"><v>1</v></c></row>\
        <row r="3"><c r="A3" t="s"><v>6</v></c><c r="B3" s="5"><v>45689</v></c><c r="C3" s="4"><f>SUM(C2/12.35)</f><v>99.95</v></c>\
        <c r="D3" t="e"><v>#DIV/0!</v></c><c r="E3" s="7"><v>42</v></c><c r="F3" s="6"><v>0.5</v></c><c r="G3" s="2"/></row>\
        <row r="5"><c r="A5" t="s"><v>7</v></c><c r="B5" t="s"><v>8</v></c><c r="C5" s="9"><v>12345.678</v></c><c r="D5" s="8"><v>-0.0425</v></c>\
        <c r="H5" t="str"><f>"formula"&amp;" text"</f><v>formula text</v></c></row>\
        <row r="6" spans="1:6"/></sheetData></worksheet>
        """
        let sheet2 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <x:worksheet xmlns:x="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><x:sheetData>\
        <x:row r="1"><x:c r="A1" t="inlineStr"><x:is><x:t>Hello &amp; welcome</x:t></x:is></x:c><x:c r="B1"><x:v>-3.5</x:v></x:c></x:row>\
        <x:row r="2"><x:c r="A2" t="inlineStr"><x:is><x:t>Second</x:t></x:is></x:c><x:c r="B2"><x:v>1E-3</x:v></x:c></x:row>\
        </x:sheetData></x:worksheet>
        """
        let sheet3 = """
        <?xml version="1.0" encoding="UTF-8"?>
        <worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData><row r="1"><c r="A1"><v>7</v></c></row></sheetData></worksheet>
        """
        let chart = """
        <?xml version="1.0" encoding="UTF-8"?>
        <chartsheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetViews/></chartsheet>
        """
        writeZip(at: url, entries: [
            ("[Content_Types].xml", contentTypes), ("_rels/.rels", rels), ("xl/workbook.xml", workbook),
            ("xl/_rels/workbook.xml.rels", workbookRels), ("xl/styles.xml", styles), ("xl/sharedStrings.xml", shared),
            ("xl/worksheets/sheet1.xml", sheet1), ("xl/worksheets/sheet2.xml", sheet2), ("xl/worksheets/sheet3.xml", sheet3),
            ("xl/chartsheets/sheet1.xml", chart),
        ].map { ($0.0, Data($0.1.utf8)) }, deflate: deflate)
        return url
    }

    /// A workbook with one sheet of `rows` × `columns` numbers and shared strings.
    @discardableResult
    static func largeXLSX(at url: URL, rows: Int, columns: Int) -> URL {
        var sheet = #"<?xml version="1.0" encoding="UTF-8"?><worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"><sheetData>"#
        sheet.reserveCapacity(rows * columns * 30)
        for row in 1...rows {
            sheet += "<row r=\"\(row)\">"
            for column in 0..<columns {
                let ref = "\(columnLetters(column))\(row)"
                if column == 0 { sheet += "<c r=\"\(ref)\" t=\"s\"><v>\(row % 100)</v></c>" }
                else { sheet += "<c r=\"\(ref)\"><v>\(row * 31 + column)</v></c>" }
            }
            sheet += "</row>"
        }
        sheet += "</sheetData></worksheet>"
        let shared = #"<?xml version="1.0" encoding="UTF-8"?><sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">"#
            + (0..<100).map { "<si><t>Name \($0)</t></si>" }.joined() + "</sst>"
        let workbook = #"<?xml version="1.0" encoding="UTF-8"?><workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="Big" sheetId="1" r:id="rId1"/></sheets></workbook>"#
        let rels = #"<?xml version="1.0" encoding="UTF-8"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/><Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/></Relationships>"#
        writeZip(at: url, entries: [("xl/workbook.xml", workbook), ("xl/_rels/workbook.xml.rels", rels),
                                    ("xl/sharedStrings.xml", shared), ("xl/worksheets/sheet1.xml", sheet)].map { ($0.0, Data($0.1.utf8)) },
                 deflate: true)
        return url
    }

    /// A CSV of `rows` body rows × `columns` columns (header first): ids,
    /// names with commas and quotes (quoted), amounts, dates, and text.
    static func largeCSV(rows: Int, columns: Int) -> String {
        let names = ["ID", "Name", "Amount", "Date"]
        let header: [String] = (0..<columns).map { (column: Int) -> String in column < names.count ? names[column] : "Field \(column)" }
        var out = header.joined(separator: ",") + "\n"
        out.reserveCapacity(rows * columns * 9)
        for row in 1...rows {
            var fields: [String] = []
            fields.reserveCapacity(columns)
            for column in 0..<columns {
                switch column {
                case 0: fields.append(String(row))
                case 1: fields.append(row % 7 == 0 ? "\"Person \(row), \"\"Jr\"\"\"" : "Person \(row)")
                case 2: fields.append(String(format: "%.2f", Double((row * 7919) % 100_000) / 100))
                case 3: fields.append("2025-\(String(format: "%02d", row % 12 + 1))-\(String(format: "%02d", row % 28 + 1))")
                default: fields.append("v\(row % 977)-\(column)")
                }
            }
            out += fields.joined(separator: ",") + "\n"
        }
        return out
    }

    static func columnLetters(_ index: Int) -> String {
        var index = index
        var name = ""
        repeat {
            name.insert(Character(UnicodeScalar(UInt8(65 + index % 26))), at: name.startIndex)
            index = index / 26 - 1
        } while index >= 0
        return name
    }

    // MARK: Zip

    /// A zip whose entries are deflated (as Excel writes them) or stored.
    static func writeZip(at url: URL, entries: [(String, Data)], deflate: Bool) {
        var archive = Data(), directory = Data()
        func u16(_ value: Int, into data: inout Data) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32, into data: inout Data) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        for (name, data) in entries {
            let offset = UInt32(archive.count)
            let packed = deflate ? compress(data) : nil
            let body = packed ?? data
            let nameData = Data(name.utf8)
            var common = Data()
            for value in [20, 0, packed == nil ? 0 : 8, 0, 33] { u16(value, into: &common) }
            for value in [crc32(data), UInt32(body.count), UInt32(data.count)] { u32(value, into: &common) }
            u16(nameData.count, into: &common); u16(0, into: &common)
            u32(0x0403_4b50, into: &archive); archive.append(common); archive.append(nameData); archive.append(body)
            u32(0x0201_4b50, into: &directory); u16(20, into: &directory); directory.append(common)
            for _ in 0..<3 { u16(0, into: &directory) }
            u32(0, into: &directory); u32(offset, into: &directory); directory.append(nameData)
        }
        let directoryOffset = UInt32(archive.count)
        archive.append(directory)
        u32(0x0605_4b50, into: &archive)
        for value in [0, 0, entries.count, entries.count] { u16(value, into: &archive) }
        u32(UInt32(directory.count), into: &archive); u32(directoryOffset, into: &archive); u16(0, into: &archive)
        try? FileManager.default.removeItem(at: url)
        try! archive.write(to: url)
    }

    /// Raw deflate (RFC 1951), as zip stores it.
    static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return nil }
        let capacity = data.count + 1024
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int in
                compression_encode_buffer(out.bindMemory(to: UInt8.self).baseAddress!, capacity,
                                          input.bindMemory(to: UInt8.self).baseAddress!, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard written > 0 else { return nil }
        return output.prefix(written)
    }

    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        data.withUnsafeBytes { raw in
            for byte in raw { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
