import Foundation
import Testing
import CatalogCore

@Suite struct DelimitedTextTests {
    private func rows(_ text: String, delimiter: UInt8? = nil, ext: String? = nil) -> [[String]] {
        DelimitedText.parse(Data(text.utf8), delimiter: delimiter, fileExtension: ext).grid.rows
    }

    @Test func simpleAndLineEndings() {
        #expect(rows("a,b,c\n1,2,3\n") == [["a", "b", "c"], ["1", "2", "3"]])
        #expect(rows("a,b\r\n1,2\r\n") == [["a", "b"], ["1", "2"]])
        #expect(rows("a,b\r1,2") == [["a", "b"], ["1", "2"]])
        #expect(rows("a,b\n1,2") == [["a", "b"], ["1", "2"]])
        #expect(rows("") == [])
    }

    @Test func quotes() {
        #expect(rows("\"a,b\",c\n") == [["a,b", "c"]])
        #expect(rows("\"say \"\"hi\"\"\",x\n") == [["say \"hi\"", "x"]])
        #expect(rows("\"line one\nline two\",x\r\ny,z\n") == [["line one\nline two", "x"], ["y", "z"]])
        #expect(rows("\"crlf\r\ninside\",1") == [["crlf\r\ninside", "1"]])
        // A quote inside an unquoted field is literal.
        #expect(rows("5\" disk,x\n") == [["5\" disk", "x"]])
        // Lenient: text after a closing quote is kept.
        #expect(rows("\"a\"b,c") == [["ab", "c"]])
        // Unterminated quote runs to the end.
        #expect(rows("\"open,x\ny") == [["open,x\ny"]])
        #expect(rows("\"\",\"\"\n") == [["", ""]])
    }

    @Test func emptyFieldsAndRows() {
        #expect(rows("a,,c\n,,\n") == [["a", "", "c"], ["", "", ""]])
        #expect(rows("a,b,\n") == [["a", "b", ""]])
        #expect(rows("a,b,") == [["a", "b", ""]])
        #expect(rows("a\n\nb\n") == [["a"], [""], ["b"]])
        let grid = DelimitedText.parse(Data("a,b,c\n1\n".utf8)).grid
        #expect(grid.columnCount == 3)
        #expect(grid[1, 2] == "")
        #expect(grid[5, 0] == "")
    }

    @Test func byteOrderMarksAndEncodings() {
        var bom = Data([0xEF, 0xBB, 0xBF])
        bom.append(Data("name,city\nZoë,Montréal\n".utf8))
        #expect(DelimitedText.parse(bom).grid.rows == [["name", "city"], ["Zoë", "Montréal"]])
        let utf16 = "x\ty\n1\t2\n".data(using: .utf16)! // with a BOM
        #expect(DelimitedText.parse(utf16).grid.rows == [["x", "y"], ["1", "2"]])
        // Windows-1252: "café" with é as 0xE9 isn't UTF-8.
        let latin = Data([0x63, 0x61, 0x66, 0xE9, 0x2C, 0x31, 0x0A])
        #expect(DelimitedText.parse(latin).grid.rows == [["café", "1"]])
    }

    @Test func sniffsTheDelimiter() {
        #expect(DelimitedText.parse(Data("a;b;c\n1;2,5;3\n4;5;6\n".utf8)).delimiter == UInt8(ascii: ";"))
        #expect(DelimitedText.parse(Data("a\tb\n1\t2\n".utf8)).delimiter == UInt8(ascii: "\t"))
        #expect(DelimitedText.parse(Data("a|b|c\n1|2|3\n".utf8)).delimiter == UInt8(ascii: "|"))
        // Commas inside quotes don't count.
        #expect(DelimitedText.parse(Data("\"a,b,c\";d\n\"e,f\";g\n".utf8)).delimiter == UInt8(ascii: ";"))
        #expect(DelimitedText.parse(Data("one column\nsecond\n".utf8)).delimiter == UInt8(ascii: ","))
        // A .tsv file with a single column stays tab-delimited.
        #expect(DelimitedText.parse(Data("only\nvalues\n".utf8), fileExtension: "tsv").delimiter == UInt8(ascii: "\t"))
        #expect(rows("a,b\n1,2\n", delimiter: UInt8(ascii: ";")) == [["a,b"], ["1,2"]])
    }

    @Test func roundTripsFormat() {
        let original = [["plain", "with,comma", "with \"quote\""], ["multi\nline", "", "end"]]
        let text = DelimitedText.format(original)
        #expect(rows(text) == original)
    }

    @Test func manyRowsAreFastAndLimited() {
        var text = "id,name,amount\n"
        for index in 0..<100_000 { text += "\(index),\"Name \(index)\",\(Double(index) * 1.5)\n" }
        let data = Data(text.utf8)
        let start = Date()
        let parsed = DelimitedText.parse(data)
        #expect(Date().timeIntervalSince(start) < 5)
        #expect(parsed.grid.rowCount == 100_001)
        #expect(parsed.grid[100_000, 1] == "Name 99999")
        let limited = DelimitedText.parse(data, maxRows: 10)
        #expect(limited.grid.rowCount == 10)
        #expect(limited.grid.truncated)
    }

    @Test func columnNames() {
        #expect(TableGrid.columnName(0) == "A")
        #expect(TableGrid.columnName(25) == "Z")
        #expect(TableGrid.columnName(26) == "AA")
        #expect(TableGrid.columnName(701) == "ZZ")
        #expect(TableGrid.columnName(702) == "AAA")
        #expect(TableGrid.columnIndex("AB12") == 27)
        #expect(TableGrid.columnIndex("a1") == 0)
        #expect(TableGrid.columnIndex("12") == nil)
        for index in [0, 5, 26, 51, 700, 16_383] { #expect(TableGrid.columnIndex(Substring(TableGrid.columnName(index))) == index) }
    }
}

@Suite struct ZipAndXLSXTests {
    @Test func zipRoundTripStoredAndDeflated() throws {
        let big = Data(String(repeating: "compressible text ", count: 2000).utf8)
        let small = Data("x".utf8)
        for compress in [false, true] {
            let zip = ZipArchive.archive([("a/big.txt", big), ("small.txt", small), ("empty", Data())], compress: compress)
            let archive = try ZipArchive(data: zip)
            #expect(archive.entries.map(\.name) == ["a/big.txt", "small.txt", "empty"])
            #expect(try archive.data(for: "a/big.txt") == big)
            #expect(try archive.data(for: "small.txt") == small)
            #expect(try archive.data(for: "empty") == Data())
            #expect(archive.entries[0].method == (compress ? 8 : 0))
            #expect(archive.entries[0].crc32 == ZipArchive.crc32(big))
            #expect(throws: ZipArchive.Failure.missing("nope")) { try archive.data(for: "nope") }
        }
        #expect(ZipArchive.crc32(Data("123456789".utf8)) == 0xCBF4_3926)
    }

    @Test func zipRejectsGarbage() {
        #expect(throws: ZipArchive.Failure.notAZip) { try ZipArchive(data: Data("not a zip at all, clearly".utf8)) }
        #expect(throws: ZipArchive.Failure.notAZip) { try ZipArchive(data: Data()) }
        var zip = ZipArchive.archive([("a.txt", Data(String(repeating: "abc", count: 100).utf8))])
        // Corrupt the local header signature.
        zip[0] = 0
        let archive = try? ZipArchive(data: zip)
        #expect(archive != nil)
        #expect(throws: (any Error).self) { try archive?.data(for: "a.txt") }
    }

    @Test func workbookSheetsAndValues() throws {
        let data = XLSXWriter.workbook([
            ("Budget", [
                [.text("Item"), .text("Qty"), .text("Price"), .text("Bought"), .text("Share"), .text("Paid")],
                [.text("Tea & biscuits"), .number(2), .number(4.5), .date(45_658), .percent(0.125), .bool(true)],
                [.inline("Notebook <A5>"), .number(1), .number(0.1 + 0.2), .empty, .empty, .bool(false)],
                [],
                [.empty, .empty, .text("Item")],
            ]),
            ("Second sheet", [[.number(1e20), .number(-3)]]),
        ])
        let reader = try XLSXReader(data: data)
        #expect(reader.sheets.map(\.name) == ["Budget", "Second sheet"])
        let grid = try reader.grid(reader.sheets[0])
        #expect(grid.rows[0] == ["Item", "Qty", "Price", "Bought", "Share", "Paid"])
        #expect(grid.rows[1] == ["Tea & biscuits", "2", "4.5", "2025-01-01", "12.50%", "TRUE"])
        #expect(grid.rows[2] == ["Notebook <A5>", "1", "0.3", "", "", "FALSE"])
        #expect(grid.rows[3] == [])
        #expect(grid.rows[4] == ["", "", "Item"])
        #expect(grid.columnCount == 6)
        let second = try reader.grid(reader.sheets[1])
        #expect(second.rows == [["1E+20", "-3"]])
        let limited = try reader.grid(reader.sheets[0], maxRows: 2)
        #expect(limited.rowCount == 2)
        #expect(limited.truncated)
    }

    @Test func workbookRejectsOtherZips() {
        let zip = ZipArchive.archive([("word/document.xml", Data("<w/>".utf8))])
        #expect(throws: XLSXReader.Failure.notAWorkbook) { try XLSXReader(data: zip) }
        #expect(throws: XLSXReader.Failure.notAWorkbook) { try XLSXReader(data: Data("a,b\n".utf8)) }
    }

    @Test func numberFormats() {
        #expect(XLSXReader.format(45_658, formatID: 14) == "2025-01-01")
        #expect(XLSXReader.format(45_658.75, formatID: 22) == "2025-01-01 18:00")
        #expect(XLSXReader.format(0.5, formatID: 20) == "12:00")
        #expect(XLSXReader.format(1, formatID: 14) == "1900-01-01")
        #expect(XLSXReader.format(61, formatID: 14) == "1900-03-01")
        #expect(XLSXReader.format(0, formatID: 14, date1904: true) == "1904-01-01")
        #expect(XLSXReader.format(45_658, formatID: 164, code: "dd/mm/yyyy") == "2025-01-01")
        #expect(XLSXReader.format(0.25, formatID: 165, code: "[h]:mm:ss") == "06:00")
        #expect(XLSXReader.format(12.5, formatID: 166, code: "\"Days:\" 0.00") == "12.5")
        #expect(XLSXReader.format(0.4567, formatID: 167, code: "0.0%") == "45.7%")
        #expect(XLSXReader.format(0.42, formatID: 9) == "42%")
        #expect(XLSXReader.format(1234, formatID: 0) == "1234")
        #expect(XLSXReader.format(-0.5, formatID: 2) == "-0.5")
        // A currency format with "m" in a quoted word isn't a date.
        #expect(XLSXReader.format(3, formatID: 168, code: "\"mm\" #,##0") == "3")
    }
}
