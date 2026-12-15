import AppKit
import Compression
import PDFKit
import QuickLookThumbnailing

/// Word, Pages, Numbers and Excel documents, shown read-only (Excel
/// workbooks Catalog can read go to its own grid instead, `SpreadsheetPane`,
/// and come here only when it can't): what Catalog recognises, how
/// a file is checked before Quick Look renders it, the fallbacks when it
/// can't (a Pages file's embedded preview, a Word file's text through
/// `NSAttributedString`), its text for search and the assistant, its
/// thumbnail, and which app opens it. Everything here but `DocumentApps`
/// runs off the main thread too.
enum DocumentFormat: String, CaseIterable {
    /// Office Open XML (`.docx`, `.docm`, `.dotx`).
    case word
    /// Word 97–2004 (`.doc`), an OLE compound file (or, often, RTF or HTML
    /// under that name).
    case wordLegacy
    /// Pages: a zip (`Index/*.iwa`) since Pages 5, or a package folder.
    case pages
    /// Numbers: stored as Pages is.
    case numbers
    /// Excel: Office Open XML (`.xlsx`, `.xlsm`) or Excel 97–2004 (`.xls`, OLE).
    case excel

    static let extensions: [String: DocumentFormat] = [
        "docx": .word, "docm": .word, "dotx": .word,
        "doc": .wordLegacy, "pages": .pages,
        "numbers": .numbers, "xlsx": .excel, "xlsm": .excel, "xls": .excel,
    ]

    /// Pages and Numbers, which share iWork's file layout.
    var isIWork: Bool { self == .pages || self == .numbers }

    init?(url: URL) {
        guard let format = Self.extensions[url.pathExtension.lowercased()] else { return nil }
        self = format
    }

    var displayName: String {
        switch self {
        case .word: "Word document"
        case .wordLegacy: "Word 97–2004 document"
        case .pages: "Pages document"
        case .numbers: "Numbers spreadsheet"
        case .excel: "Excel workbook"
        }
    }

    /// The badge on a document's picture in a note.
    var badge: String {
        switch self {
        case .word, .wordLegacy: "Word"
        case .pages: "Pages"
        case .numbers: "Numbers"
        case .excel: "Excel"
        }
    }
}

enum DocumentFile {
    static func isDocument(_ url: URL) -> Bool { DocumentFormat(url: url) != nil }

    /// A Pages or Numbers package folder (an older or "package" save),
    /// which lists as a file rather than a folder.
    static func isPackage(_ url: URL) -> Bool {
        DocumentFormat(url: url)?.isIWork == true
            && (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    }

    // MARK: Checking

    /// How a document will be shown.
    enum Rendering: Equatable {
        /// Quick Look's system generator (high fidelity).
        case quickLook
        /// Read with `NSAttributedString` (a `.doc` that's really RTF or
        /// HTML, or a Word file when Quick Look is unavailable).
        case text
        /// A Pages file's embedded preview: its PDF (every page) or picture
        /// (the first page).
        case embeddedPDF(Data)
        case embeddedImage(Data)
    }

    enum Problem: Error, Equatable {
        case missing
        case unreadable
        case damaged(DocumentFormat)

        var message: String {
            switch self {
            case .missing: "The file is no longer there."
            case .unreadable: "Catalog doesn’t have permission to read it."
            case .damaged(.pages): "It may be damaged, or saved in a Pages format macOS can’t preview."
            case .damaged(.numbers): "It may be damaged, or saved in a Numbers format macOS can’t preview."
            case .damaged(.excel): "It may be damaged, or not really an Excel workbook."
            case .damaged: "It may be damaged, or not really a Word document."
            }
        }
    }

    /// Decides how to show `url` by looking at its structure (the zip's
    /// directory, a package's entries, a `.doc`'s signature), never by
    /// parsing the document. Off the main thread.
    static func rendering(for url: URL, quickLook: Bool = true) -> Result<Rendering, Problem> {
        guard let format = DocumentFormat(url: url) else { return .failure(.damaged(.word)) }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return .failure(.missing) }
        guard FileManager.default.isReadableFile(atPath: url.path) else { return .failure(.unreadable) }
        switch format {
        case .word:
            if quickLook, let zip = ZipArchive(url: url), zip.contains("word/document.xml") { return .success(.quickLook) }
            return attributedText(url) != nil ? .success(.text) : .failure(.damaged(format))
        case .wordLegacy:
            if quickLook, isCompoundFile(url) { return .success(.quickLook) }
            return attributedText(url) != nil ? .success(.text) : .failure(.damaged(format))
        case .pages, .numbers:
            let entries = pagesEntries(url, isDirectory: isDirectory.boolValue)
            if quickLook, let entries, entries.contains(where: Self.isPagesBody) { return .success(.quickLook) }
            if let preview = embeddedPreview(url) { return .success(preview) }
            return .failure(.damaged(format))
        case .excel:
            if quickLook, isCompoundFile(url) || ZipArchive(url: url)?.contains("xl/workbook.xml") == true { return .success(.quickLook) }
            return .failure(.damaged(format))
        }
    }

    /// An IWA document (`Index/Document.iwa`, or `Index.zip` in a package)
    /// or an iWork '09 one (`index.xml`, `index.xml.gz`).
    private static func isPagesBody(_ entry: String) -> Bool {
        let lower = entry.lowercased()
        return (lower.hasPrefix("index/") && lower.hasSuffix(".iwa")) || lower == "index.zip"
            || lower == "index.xml" || lower == "index.xml.gz"
    }

    /// A Pages file's entries: the zip's, or the package's (relative paths).
    static func pagesEntries(_ url: URL, isDirectory: Bool) -> [String]? {
        if !isDirectory { return ZipArchive(url: url)?.names }
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { return nil }
        let base = url.standardizedFileURL.path + "/"
        var names: [String] = []
        while let item = enumerator.nextObject() as? URL, names.count < 4000 {
            let path = item.standardizedFileURL.path
            if path.hasPrefix(base) { names.append(String(path.dropFirst(base.count))) }
        }
        return names
    }

    /// Reads one entry of a Pages file (zip or package).
    static func pagesEntry(_ url: URL, named name: String) -> Data? {
        if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return try? Data(contentsOf: url.appendingPathComponent(name), options: .mappedIfSafe)
        }
        return ZipArchive(url: url)?.data(name)
    }

    /// The preview Pages (and Numbers) embeds: `QuickLook/Preview.pdf`
    /// (iWork '09, every page), else `preview.jpg` or
    /// `QuickLook/Thumbnail.jpg` (the first page).
    static func embeddedPreview(_ url: URL) -> Rendering? {
        guard DocumentFormat(url: url)?.isIWork == true else { return nil }
        if let pdf = pagesEntry(url, named: "QuickLook/Preview.pdf"), pdf.prefix(1024).range(of: Data("%PDF".utf8)) != nil,
           PDFDocument(data: pdf)?.pageCount ?? 0 > 0 {
            return .embeddedPDF(pdf)
        }
        for name in ["preview.jpg", "QuickLook/Thumbnail.jpg", "preview-web.jpg"] {
            if let data = pagesEntry(url, named: name), CGImageSourceCreateWithData(data as CFData, nil).flatMap({ CGImageSourceGetCount($0) > 0 ? $0 : nil }) != nil {
                return .embeddedImage(data)
            }
        }
        return nil
    }

    /// An OLE2 compound file, as Word 97–2004 writes.
    static func isCompoundFile(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: 8)) == Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1])
    }

    // MARK: Text

    /// Word files larger than this aren't read into text (for the
    /// assistant, search and the fallback view).
    static let textByteLimit = 64 * 1024 * 1024

    /// A Word file through AppKit's readers (Office Open XML, Word 97,
    /// and RTF or HTML saved as `.doc`). Off the main thread; nil when it
    /// can't be read.
    static func attributedText(_ url: URL) -> NSAttributedString? {
        guard let format = DocumentFormat(url: url), format == .word || format == .wordLegacy,
              let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber,
              size.intValue <= textByteLimit, let data = try? Data(contentsOf: url) else { return nil }
        var types: [NSAttributedString.DocumentType] = []
        if format == .word || data.starts(with: Data("PK".utf8)) { types.append(.officeOpenXML) }
        if data.starts(with: Data([0xD0, 0xCF, 0x11, 0xE0])) { types.append(.docFormat) }
        if data.starts(with: Data("{\\rtf".utf8)) { types.append(.rtf) }
        // HTML must be read on the main thread (WebKit); an RTF or Word
        // reader is fine anywhere.
        for type in types {
            if let text = try? NSAttributedString(data: data, options: [.documentType: type], documentAttributes: nil),
               text.length > 0 || type != .docFormat {
                return text
            }
        }
        return nil
    }

    /// The document's words, for the status line, find and the assistant:
    /// a Word file's text, or a Pages file's embedded PDF's. Nil for a
    /// modern Pages file (its text is only inside its IWA archives).
    static func plainText(_ url: URL) -> String? {
        switch DocumentFormat(url: url) {
        case .word?, .wordLegacy?:
            return attributedText(url)?.string
        case .pages?, .numbers?:
            if case .embeddedPDF(let data)? = embeddedPreview(url) { return PDFDocument(data: data)?.string }
            return nil
        case .excel?, nil:
            return nil
        }
    }

    /// A file's version: what changes when it's saved (an atomic save is a
    /// new file), not when it's only read. A package's is its folder's
    /// plus its newest entry's.
    struct Version: Equatable {
        let inode: UInt64
        let modified: Date?
        let size: UInt64
        let contents: Date?

        init?(_ url: URL) {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
            inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
            modified = attributes[.modificationDate] as? Date
            size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
            if attributes[.type] as? FileAttributeType == .typeDirectory {
                let entries = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.contentModificationDateKey])
                var newest: Date?
                while let entry = entries?.nextObject() as? URL {
                    if let date = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                       newest.map({ date > $0 }) ?? true { newest = date }
                }
                contents = newest
            } else {
                contents = nil
            }
        }
    }

    static func wordCount(_ text: String) -> Int {
        text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
    }
}

// MARK: - Thumbnails

/// A document's first page as a picture, for the thumbnail pipeline
/// (browser tiles, note embeds, the assistant's transcript): Quick Look's
/// thumbnail, else a Pages file's embedded preview. Off the main thread.
enum DocumentThumbnail {
    static func handles(_ url: URL) -> Bool { DocumentFile.isDocument(url) }

    static func render(_ url: URL, pixels: Int, timeout: TimeInterval = 20) -> CGImage? {
        if let image = quickLook(url, pixels: pixels, timeout: timeout) { return onPage(image, pixels: pixels) }
        switch DocumentFile.embeddedPreview(url) {
        case .embeddedPDF(let data)?:
            guard let provider = CGDataProvider(data: data as CFData), let pdf = CGPDFDocument(provider),
                  let page = pdf.page(at: 1) else { return nil }
            return PDFThumbnail.render(page, pixels: pixels)
        case .embeddedImage(let data)?:
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels,
                  ] as CFDictionary) else { return nil }
            return onPage(image, pixels: pixels)
        default:
            return nil
        }
    }

    /// Quick Look's page picture (no icon decoration), waited for.
    static func quickLook(_ url: URL, pixels: Int, timeout: TimeInterval) -> CGImage? {
        precondition(!Thread.isMainThread)
        let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: pixels, height: pixels), scale: 1,
                                                   representationTypes: .thumbnail)
        let done = DispatchSemaphore(value: 0)
        let box = ImageBox()
        QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
            box.image = representation?.cgImage
            done.signal()
        }
        if done.wait(timeout: .now() + timeout) == .timedOut {
            QLThumbnailGenerator.shared.cancel(request)
            return nil
        }
        return box.image
    }

    private final class ImageBox: @unchecked Sendable { var image: CGImage? }

    /// The page on white with a hairline edge, as a PDF's first page is,
    /// so a white page still reads as one on a light background.
    static func onPage(_ image: CGImage, pixels: Int) -> CGImage? {
        let width = image.width, height = image.height
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return image }
        let rect = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(rect)
        context.interpolationQuality = .high
        context.draw(image, in: rect)
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.12))
        context.setLineWidth(1)
        context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
        return context.makeImage() ?? image
    }
}

// MARK: - Opening elsewhere

/// The app a document opens in from its tab: Word for Word files when it's
/// installed (Pages beside it), Pages for Pages files (and Word files
/// without Word), else the default app, else Finder.
struct DocumentApp: Equatable {
    enum Kind: Equatable { case app(bundleID: String), defaultApp, finder }
    let kind: Kind
    let title: String
    let url: URL?
}

enum DocumentApps {
    static let pagesID = "com.apple.iWork.Pages"
    static let wordID = "com.microsoft.Word"
    static let numbersID = "com.apple.iWork.Numbers"
    static let excelID = "com.microsoft.Excel"

    /// Finds an installed app by bundle identifier (tests and test-mode
    /// launches substitute their own).
    nonisolated(unsafe) static var locate: (String) -> URL? = { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    /// The file's default app, when it has one.
    nonisolated(unsafe) static var defaultApp: (URL) -> URL? = { NSWorkspace.shared.urlForApplication(toOpen: $0) }

    /// Every way to open `url`, the button's first; the rest go in the
    /// menu beside it. Reveal in Finder is always last.
    static func choices(for url: URL, locate: (String) -> URL? = locate, defaultApp: (URL) -> URL? = defaultApp) -> [DocumentApp] {
        var apps: [DocumentApp] = []
        let format = DocumentFormat(url: url)
        let wanted: [(String, String)] = switch format {
        case .pages?: [(pagesID, "Pages")]
        case .word?, .wordLegacy?: [(wordID, "Word"), (pagesID, "Pages")]
        case .numbers?: [(numbersID, "Numbers")]
        case .excel?: [(excelID, "Excel"), (numbersID, "Numbers")]
        // CSV and TSV: Numbers first, it's always there.
        case nil where ["csv", "tsv"].contains(url.pathExtension.lowercased()): [(numbersID, "Numbers"), (excelID, "Excel")]
        case nil: []
        }
        for (id, name) in wanted {
            if let app = locate(id) { apps.append(DocumentApp(kind: .app(bundleID: id), title: "Open in \(name)", url: app)) }
        }
        if apps.isEmpty, let app = defaultApp(url) {
            apps.append(DocumentApp(kind: .defaultApp, title: "Open in Default App", url: app))
        }
        apps.append(DocumentApp(kind: .finder, title: "Reveal in Finder", url: nil))
        return apps
    }
}

// MARK: - Zip

/// Reads entries of a zip file (Office Open XML and Pages files are zips)
/// without unpacking it: the central directory, then single entries,
/// stored or deflated, on demand. ZIP64 offsets are followed.
struct ZipArchive {
    struct Entry {
        let name: String
        let method: UInt16
        let compressedSize: UInt64
        let size: UInt64
        let localOffset: UInt64
    }

    let url: URL
    let entries: [Entry]
    var names: [String] { entries.map(\.name) }
    /// Entries larger than this aren't inflated.
    static let entryByteLimit: UInt64 = 256 * 1024 * 1024

    init?(url: URL) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd(), length >= 22 else { return nil }
        // The end record sits in the last 64 KiB (its comment is at most that long).
        let tailLength = min(length, 65_557)
        guard (try? handle.seek(toOffset: length - tailLength)) != nil, let tail = try? handle.read(upToCount: Int(tailLength)),
              tail.count == Int(tailLength) else { return nil }
        let bytes = [UInt8](tail)
        guard let end = stride(from: bytes.count - 22, through: 0, by: -1).first(where: { Self.u32(bytes, $0) == 0x0605_4b50 }) else { return nil }
        var count = UInt64(Self.u16(bytes, end + 10))
        var directorySize = UInt64(Self.u32(bytes, end + 12))
        var directoryOffset = UInt64(Self.u32(bytes, end + 16))
        // ZIP64: the locator just before points at the larger end record.
        if (directoryOffset == 0xFFFF_FFFF || count == 0xFFFF), end >= 20, Self.u32(bytes, end - 20) == 0x0706_4b50 {
            let recordOffset = Self.u64(bytes, end - 12)
            guard (try? handle.seek(toOffset: recordOffset)) != nil, let record = try? handle.read(upToCount: 56), record.count == 56 else { return nil }
            let r = [UInt8](record)
            guard Self.u32(r, 0) == 0x0606_4b50 else { return nil }
            count = Self.u64(r, 32)
            directorySize = Self.u64(r, 40)
            directoryOffset = Self.u64(r, 48)
        }
        guard directorySize < 64 * 1024 * 1024, directoryOffset + directorySize <= length,
              (try? handle.seek(toOffset: directoryOffset)) != nil,
              let directory = try? handle.read(upToCount: Int(directorySize)), directory.count == Int(directorySize) else { return nil }
        let d = [UInt8](directory)
        var entries: [Entry] = []
        var position = 0
        while entries.count < count, position + 46 <= d.count, Self.u32(d, position) == 0x0201_4b50 {
            let method = Self.u16(d, position + 10)
            var compressed = UInt64(Self.u32(d, position + 20))
            var size = UInt64(Self.u32(d, position + 24))
            let nameLength = Int(Self.u16(d, position + 28))
            let extraLength = Int(Self.u16(d, position + 30))
            let commentLength = Int(Self.u16(d, position + 32))
            var offset = UInt64(Self.u32(d, position + 42))
            let nameStart = position + 46
            guard nameStart + nameLength + extraLength <= d.count else { break }
            let name = String(decoding: d[nameStart..<nameStart + nameLength], as: UTF8.self)
            // ZIP64 extra field: the 64-bit values for those that overflowed, in order.
            var extra = nameStart + nameLength
            let extraEnd = extra + extraLength
            while extra + 4 <= extraEnd {
                let tag = Self.u16(d, extra), length = Int(Self.u16(d, extra + 2))
                if tag == 0x0001 {
                    var field = extra + 4
                    if size == 0xFFFF_FFFF, field + 8 <= extraEnd { size = Self.u64(d, field); field += 8 }
                    if compressed == 0xFFFF_FFFF, field + 8 <= extraEnd { compressed = Self.u64(d, field); field += 8 }
                    if offset == 0xFFFF_FFFF, field + 8 <= extraEnd { offset = Self.u64(d, field) }
                }
                extra += 4 + length
            }
            entries.append(Entry(name: name, method: method, compressedSize: compressed, size: size, localOffset: offset))
            position = extraEnd + commentLength
        }
        guard !entries.isEmpty || count == 0 else { return nil }
        self.url = url
        self.entries = entries
    }

    func contains(_ name: String) -> Bool { entries.contains { $0.name == name } }

    /// One entry's bytes; nil when it's missing, too big, encrypted or in a
    /// method other than stored or deflated.
    func data(_ name: String) -> Data? {
        guard let entry = entries.first(where: { $0.name == name }), entry.size <= Self.entryByteLimit,
              entry.compressedSize <= Self.entryByteLimit,
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: entry.localOffset)) != nil, let header = try? handle.read(upToCount: 30), header.count == 30 else { return nil }
        let h = [UInt8](header)
        guard Self.u32(h, 0) == 0x0403_4b50, Self.u16(h, 6) & 1 == 0 else { return nil }
        let skip = UInt64(Self.u16(h, 26)) + UInt64(Self.u16(h, 28))
        guard (try? handle.seek(toOffset: entry.localOffset + 30 + skip)) != nil,
              let packed = try? handle.read(upToCount: Int(entry.compressedSize)), packed.count == Int(entry.compressedSize) else { return nil }
        switch entry.method {
        case 0: return packed
        case 8: return Self.inflate(packed, size: Int(entry.size))
        default: return nil
        }
    }

    /// Raw deflate (Compression's ZLIB is RFC 1951, without a header).
    static func inflate(_ data: Data, size: Int) -> Data? {
        guard size > 0 else { return Data() }
        var output = Data(count: size)
        let written = output.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) -> Int in
            data.withUnsafeBytes { (input: UnsafeRawBufferPointer) -> Int in
                guard let source = input.bindMemory(to: UInt8.self).baseAddress,
                      let destination = out.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(destination, size, source, data.count, nil, COMPRESSION_ZLIB)
            }
        }
        return written == size ? output : nil
    }

    private static func u16(_ b: [UInt8], _ i: Int) -> UInt16 { UInt16(b[i]) | UInt16(b[i + 1]) << 8 }
    private static func u32(_ b: [UInt8], _ i: Int) -> UInt32 {
        UInt32(b[i]) | UInt32(b[i + 1]) << 8 | UInt32(b[i + 2]) << 16 | UInt32(b[i + 3]) << 24
    }
    private static func u64(_ b: [UInt8], _ i: Int) -> UInt64 { UInt64(u32(b, i)) | UInt64(u32(b, i + 4)) << 32 }
}
