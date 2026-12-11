import AppKit

/// Word and Pages fixtures written on the fly (nothing binary is committed).
/// A `.docx` is written as Word does, by hand: a zip of WordprocessingML
/// with a title, headings, bold and italic runs, a bulleted list, a table
/// and an inline picture. There is no writer for Pages' IWA format, so the
/// Pages fixtures are synthetic: a zip holding only `preview.jpg`, and a
/// package folder holding only `QuickLook/Preview.pdf` — enough for
/// Catalog's embedded-preview fallback, not for Quick Look's renderer.
enum DocumentFixtures {

    /// A Word document. `paragraphs` adds that many filler paragraphs (for
    /// a long document); `marker` is a word placed in the body to search for.
    @discardableResult
    static func docx(at url: URL, title: String = "Quarterly Field Report", paragraphs: Int = 0,
                     marker: String = "heron") -> URL {
        let w = #"xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships" xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture""#
        func run(_ text: String, bold: Bool = false, italic: Bool = false) -> String {
            let props = (bold ? "<w:b/>" : "") + (italic ? "<w:i/>" : "")
            return "<w:r>" + (props.isEmpty ? "" : "<w:rPr>\(props)</w:rPr>") + "<w:t xml:space=\"preserve\">\(escape(text))</w:t></w:r>"
        }
        func paragraph(_ runs: String, style: String? = nil, list: Bool = false) -> String {
            var props = style.map { "<w:pStyle w:val=\"\($0)\"/>" } ?? ""
            if list { props += "<w:numPr><w:ilvl w:val=\"0\"/><w:numId w:val=\"1\"/></w:numPr>" }
            return "<w:p>" + (props.isEmpty ? "" : "<w:pPr>\(props)</w:pPr>") + runs + "</w:p>"
        }
        func cell(_ text: String, header: Bool = false) -> String {
            "<w:tc><w:tcPr><w:tcW w:w=\"3000\" w:type=\"dxa\"/></w:tcPr>" + paragraph(run(text, bold: header)) + "</w:tc>"
        }
        let rows = [["Site", "Sightings", "Notes"], ["North marsh", "12", "Grey \(marker)"], ["Estuary", "7", "Low tide"]]
        let borders: String = ["top", "left", "bottom", "right", "insideH", "insideV"].map { (edge: String) -> String in
            "<w:\(edge) w:val=\"single\" w:sz=\"6\" w:space=\"0\" w:color=\"808080\"/>"
        }.joined()
        var table = "<w:tbl><w:tblPr><w:tblStyle w:val=\"TableGrid\"/><w:tblW w:w=\"9000\" w:type=\"dxa\"/>"
        table += "<w:tblBorders>\(borders)</w:tblBorders></w:tblPr>"
        table += "<w:tblGrid><w:gridCol w:w=\"3000\"/><w:gridCol w:w=\"3000\"/><w:gridCol w:w=\"3000\"/></w:tblGrid>"
        for (index, row) in rows.enumerated() {
            let cells: String = row.map { (text: String) -> String in cell(text, header: index == 0) }.joined()
            table += "<w:tr>\(cells)</w:tr>"
        }
        table += "</w:tbl>"
        let cx = 2_286_000, cy = 1_143_000   // 2.5 × 1.25 inches, in EMU
        let picture = """
        <w:p><w:r><w:drawing><wp:inline distT="0" distB="0" distL="0" distR="0"><wp:extent cx="\(cx)" cy="\(cy)"/>\
        <wp:docPr id="1" name="Chart"/><a:graphic><a:graphicData uri="http://schemas.openxmlformats.org/drawingml/2006/picture">\
        <pic:pic><pic:nvPicPr><pic:cNvPr id="1" name="chart.png"/><pic:cNvPicPr/></pic:nvPicPr>\
        <pic:blipFill><a:blip r:embed="rIdImage1"/><a:stretch><a:fillRect/></a:stretch></pic:blipFill>\
        <pic:spPr><a:xfrm><a:off x="0" y="0"/><a:ext cx="\(cx)" cy="\(cy)"/></a:xfrm><a:prstGeom prst="rect"><a:avLst/></a:prstGeom></pic:spPr>\
        </pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
        """
        var body = paragraph(run(title), style: "Title")
        body += paragraph(run("Summary"), style: "Heading1")
        body += paragraph(run("This season’s survey covered ") + run("three sites", bold: true) + run(" and recorded a ")
            + run("record", italic: true) + run(" number of wading birds, including the \(marker)."))
        body += paragraph(run("Highlights"), style: "Heading2")
        for item in ["Nesting pairs up a fifth on last year", "Two new sites surveyed", "Water levels stable"] {
            body += paragraph(run(item), list: true)
        }
        body += paragraph(run("Counts"), style: "Heading2")
        body += table
        body += paragraph(run("Sightings by month:", italic: true))
        body += picture
        let filler = "The survey team walked each transect at dawn, noting species, counts and behaviour, and photographed nests from the hides. "
        for index in 0..<paragraphs {
            if index % 12 == 0 { body += paragraph(run("Section \(index / 12 + 1)"), style: "Heading1") }
            body += paragraph(run(String(repeating: filler, count: 3)))
        }
        body += "<w:sectPr><w:pgSz w:w=\"12240\" w:h=\"15840\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\" w:header=\"720\" w:footer=\"720\" w:gutter=\"0\"/></w:sectPr>"
        let document = "<?xml version=\"1.0\" encoding=\"UTF-8\" standalone=\"yes\"?><w:document \(w)><w:body>\(body)</w:body></w:document>"

        func style(_ id: String, _ name: String, size: Int, bold: Bool, color: String = "1F3864", after: Int = 120) -> String {
            "<w:style w:type=\"paragraph\" w:styleId=\"\(id)\"><w:name w:val=\"\(name)\"/><w:basedOn w:val=\"Normal\"/><w:next w:val=\"Normal\"/><w:qFormat/>"
                + "<w:pPr><w:keepNext/><w:spacing w:before=\"240\" w:after=\"\(after)\"/><w:outlineLvl w:val=\"\(id == "Title" ? 0 : id == "Heading1" ? 0 : 1)\"/></w:pPr>"
                + "<w:rPr>" + (bold ? "<w:b/>" : "") + "<w:color w:val=\"\(color)\"/><w:sz w:val=\"\(size)\"/></w:rPr></w:style>"
        }
        let styles = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">\
        <w:docDefaults><w:rPrDefault><w:rPr><w:rFonts w:ascii="Helvetica Neue" w:hAnsi="Helvetica Neue"/><w:sz w:val="22"/></w:rPr></w:rPrDefault>\
        <w:pPrDefault><w:pPr><w:spacing w:after="120" w:line="276" w:lineRule="auto"/></w:pPr></w:pPrDefault></w:docDefaults>\
        <w:style w:type="paragraph" w:default="1" w:styleId="Normal"><w:name w:val="Normal"/><w:qFormat/></w:style>\
        \(style("Title", "Title", size: 52, bold: true, color: "000000", after: 240))\(style("Heading1", "heading 1", size: 32, bold: true))\
        \(style("Heading2", "heading 2", size: 26, bold: true, color: "2F5496"))\
        <w:style w:type="table" w:styleId="TableGrid"><w:name w:val="Table Grid"/></w:style></w:styles>
        """
        let numbering = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:numbering xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main">\
        <w:abstractNum w:abstractNumId="0"><w:lvl w:ilvl="0"><w:start w:val="1"/><w:numFmt w:val="bullet"/><w:lvlText w:val="•"/>\
        <w:lvlJc w:val="left"/><w:pPr><w:ind w:left="720" w:hanging="360"/></w:pPr></w:lvl></w:abstractNum>\
        <w:num w:numId="1"><w:abstractNumId w:val="0"/></w:num></w:numbering>
        """
        let contentTypes = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>\
        <Default Extension="xml" ContentType="application/xml"/><Default Extension="png" ContentType="image/png"/>\
        <Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>\
        <Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/>\
        <Override PartName="/word/numbering.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.numbering+xml"/></Types>
        """
        let rootRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>
        """
        let documentRels = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">\
        <Relationship Id="rIdStyles" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>\
        <Relationship Id="rIdNumbering" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/numbering" Target="numbering.xml"/>\
        <Relationship Id="rIdImage1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/chart.png"/></Relationships>
        """
        writeZip(at: url, entries: [
            ("[Content_Types].xml", Data(contentTypes.utf8)),
            ("_rels/.rels", Data(rootRels.utf8)),
            ("word/document.xml", Data(document.utf8)),
            ("word/styles.xml", Data(styles.utf8)),
            ("word/numbering.xml", Data(numbering.utf8)),
            ("word/_rels/document.xml.rels", Data(documentRels.utf8)),
            ("word/media/chart.png", chartPNG()),
        ])
        return url
    }

    /// A Word 97–2004 file, written by AppKit's `.doc` writer.
    @discardableResult
    static func doc(at url: URL, text: String = "Legacy memo\nWritten in the Word 97 format.\n") -> URL {
        let string = NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 12)])
        let data = try! string.data(from: NSRange(location: 0, length: string.length),
                                    documentAttributes: [.documentType: NSAttributedString.DocumentType.docFormat])
        try! data.write(to: url)
        return url
    }

    /// A Pages-named zip holding only `preview.jpg` (no document body):
    /// Catalog shows the embedded picture.
    @discardableResult
    static func pagesWithPreviewImage(at url: URL, title: String = "Garden Plan") -> URL {
        writeZip(at: url, entries: [
            ("Metadata/Properties.plist", Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict/></plist>".utf8)),
            ("preview.jpg", pageJPEG(title: title)),
        ])
        return url
    }

    /// A Pages package folder holding only `QuickLook/Preview.pdf` (iWork
    /// '09's layout, without its `index.xml.gz`): Catalog shows the PDF.
    @discardableResult
    static func pagesPackageWithPreviewPDF(at url: URL, pages: Int = 2, title: String = "Recipe Book") -> URL {
        let folder = url.appendingPathComponent("QuickLook", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let pdf = folder.appendingPathComponent("Preview.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = CGContext(pdf as CFURL, mediaBox: &box, nil)!
        for page in 1...max(1, pages) {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            (title as NSString).draw(at: NSPoint(x: 72, y: 690), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28)])
            ("Page \(page): flour, butter, sugar and a pinch of salt." as NSString)
                .draw(at: NSPoint(x: 72, y: 640), withAttributes: [.font: NSFont.systemFont(ofSize: 13)])
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
        return url
    }

    /// Bytes that aren't a document, under a document's name.
    @discardableResult
    static func corrupt(at url: URL) -> URL {
        try! Data("This is not a Word document, just text pretending.\n".utf8).write(to: url)
        return url
    }

    // MARK: Pictures

    /// A small bar chart, for the Word document's inline picture.
    static func chartPNG() -> Data {
        let width = 480, height = 240
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(gray: 0.97, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let colors = [CGColor(srgbRed: 0.18, green: 0.45, blue: 0.75, alpha: 1), CGColor(srgbRed: 0.95, green: 0.55, blue: 0.2, alpha: 1)]
        for (index, value) in [0.35, 0.6, 0.8, 0.5, 0.9, 0.7].enumerated() {
            context.setFillColor(colors[index % 2])
            context.fill(CGRect(x: 30 + index * 74, y: 20, width: 52, height: Int(Double(height - 50) * value)))
        }
        return png(context.makeImage()!)
    }

    /// A page with a title and lines of "text", as Pages' preview.jpg.
    static func pageJPEG(title: String) -> Data {
        let width = 612, height = 792
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { rect in
            NSColor.white.setFill(); rect.fill()
            (title as NSString).draw(at: NSPoint(x: 64, y: 700), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 30), .foregroundColor: NSColor.black])
            NSColor(srgbRed: 0.3, green: 0.6, blue: 0.35, alpha: 1).setFill()
            NSRect(x: 64, y: 470, width: 484, height: 190).fill()
            NSColor(white: 0.55, alpha: 1).setFill()
            for line in 0..<12 { NSRect(x: 64, y: 420 - line * 26, width: line % 4 == 3 ? 300 : 484, height: 9).fill() }
            return true
        }
        let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
        return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85])!
    }

    private static func png(_ image: CGImage) -> Data {
        NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])!
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
    }

    // MARK: Zip

    /// A zip of stored (uncompressed) entries, as Office and Pages read.
    static func writeZip(at url: URL, entries: [(String, Data)]) {
        var archive = Data(), directory = Data()
        func u16(_ value: Int, into data: inout Data) { withUnsafeBytes(of: UInt16(value).littleEndian) { data.append(contentsOf: $0) } }
        func u32(_ value: UInt32, into data: inout Data) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        for (name, data) in entries {
            let offset = UInt32(archive.count)
            let crc = crc32(data), size = UInt32(data.count), nameData = Data(name.utf8)
            // Version 2.0, no flags, stored, 1980-01-01 00:00.
            var common = Data()
            for value in [20, 0, 0, 0, 33] { u16(value, into: &common) }
            for value in [crc, size, size] { u32(value, into: &common) }
            u16(nameData.count, into: &common); u16(0, into: &common)
            u32(0x0403_4b50, into: &archive); archive.append(common); archive.append(nameData); archive.append(data)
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

    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
