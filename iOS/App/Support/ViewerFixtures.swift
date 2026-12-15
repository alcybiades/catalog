import UIKit
import AVFoundation
import PDFKit
import CatalogCore

/// One generated file of each kind the viewers open, in `Samples/` of the
/// test-mode fixture folder (nothing binary is committed): a PDF with an
/// outline, a short movie, a tone with tags, a torus OBJ with its
/// material, a CSV, a two-sheet workbook and a Word document.
enum ViewerFixtures {
    static let folder = "Samples"

    static func write(into root: URL) {
        let samples = root.appendingPathComponent(folder, isDirectory: true)
        try? FileManager.default.createDirectory(at: samples, withIntermediateDirectories: true)
        try? pdf().write(to: samples.appendingPathComponent("Field Guide.pdf"))
        try? DelimitedText.format(inventory()).write(to: samples.appendingPathComponent("Inventory.csv"), atomically: true, encoding: .utf8)
        try? workbook().write(to: samples.appendingPathComponent("Budget 2026.xlsx"))
        try? docx().write(to: samples.appendingPathComponent("Letter.docx"))
        writeTorus(to: samples)
        // Test mode: files from a host folder (e.g. a 100 MB PDF) for
        // performance checks: SIMCTL_CHILD_CATALOG_EXTRA_FIXTURES=/path.
        if let extra = ProcessInfo.processInfo.environment["CATALOG_EXTRA_FIXTURES"],
           let names = try? FileManager.default.contentsOfDirectory(atPath: extra) {
            for name in names where !name.hasPrefix(".") {
                try? FileManager.default.copyItem(at: URL(fileURLWithPath: extra).appendingPathComponent(name), to: samples.appendingPathComponent(name))
            }
        }
        if ProcessInfo.processInfo.environment["CATALOG_STALL_LOG"] != nil { MainThreadWatchdog.start() }
        let tone = samples.appendingPathComponent("Chime.m4a")
        let movie = samples.appendingPathComponent("Harbor Clip.mov")
        // Encoded on another thread (AVAssetWriter calls back on its own
        // queues), but waited for, so `-open` finds them at launch.
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            writeTone(to: tone)
            writeMovie(to: movie)
            done.signal()
        }
        done.wait()
    }

    /// Test mode (`CATALOG_STALL_LOG=1`): a background thread pings the main
    /// thread every 10 ms and logs each stall over 50 ms, for checking
    /// that big files open without blocking it. Lines go to
    /// `tmp/viewer-stalls.log` in the app's container.
    enum MainThreadWatchdog {
        static let logURL = FileManager.default.temporaryDirectory.appendingPathComponent("viewer-stalls.log")
        private static let queue = DispatchQueue(label: "viewer.stall-log")

        static func log(_ line: String) {
            guard ProcessInfo.processInfo.environment["CATALOG_STALL_LOG"] != nil else { return }
            let stamped = String(format: "%.3f ", Date().timeIntervalSince1970) + line + "\n"
            queue.async {
                if let handle = try? FileHandle(forWritingTo: logURL) {
                    handle.seekToEndOfFile()
                    handle.write(Data(stamped.utf8))
                    try? handle.close()
                } else {
                    try? Data(stamped.utf8).write(to: logURL)
                }
            }
        }

        static func start() {
            Thread.detachNewThread {
                var worst = 0.0
                while true {
                    let sent = Date()
                    let semaphore = DispatchSemaphore(value: 0)
                    DispatchQueue.main.async { semaphore.signal() }
                    semaphore.wait()
                    let stall = Date().timeIntervalSince(sent) * 1000
                    if stall > 50 {
                        worst = max(worst, stall)
                        log(String(format: "main stall %.0f ms (worst %.0f ms)", stall, worst))
                    }
                    Thread.sleep(forTimeInterval: 0.01)
                }
            }
        }
    }

    // MARK: PDF

    static func pdf(pages: Int = 12) -> Data {
        let bounds = CGRect(x: 0, y: 0, width: 612, height: 792)
        let data = UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
            for page in 0..<pages {
                context.beginPage()
                let title = page == 0 ? "A Field Guide to the Harbor" : "Chapter \(page): \(chapters[page % chapters.count])"
                title.draw(at: CGPoint(x: 56, y: 64), withAttributes: [.font: UIFont(name: "Georgia-Bold", size: 26) ?? .boldSystemFont(ofSize: 26)])
                let body = String(repeating: "The tide comes in twice a day, carrying kelp, driftwood and the occasional lighthouse keeper's lost hat. ", count: 9)
                (body as NSString).draw(in: CGRect(x: 56, y: 120, width: 500, height: 300),
                                        withAttributes: [.font: UIFont(name: "Georgia", size: 13) ?? .systemFont(ofSize: 13)])
                let art = Fixtures.image(size: CGSize(width: 250, height: 140), hue: CGFloat(page) / CGFloat(pages))
                art.draw(in: CGRect(x: 56, y: 440, width: 500, height: 280))
                "\(page + 1)".draw(at: CGPoint(x: 300, y: 750), withAttributes: [.font: UIFont.systemFont(ofSize: 10)])
            }
        }
        // An outline (one entry a chapter), added through PDFKit.
        guard let document = PDFDocument(data: data) else { return data }
        let root = PDFOutline()
        for page in 0..<pages {
            let item = PDFOutline()
            item.label = page == 0 ? "Introduction" : "Chapter \(page): \(chapters[page % chapters.count])"
            if let target = document.page(at: page) { item.destination = PDFDestination(page: target, at: CGPoint(x: 0, y: 792)) }
            root.insertChild(item, at: root.numberOfChildren)
        }
        document.outlineRoot = root
        return document.dataRepresentation() ?? data
    }

    private static let chapters = ["Tides", "Gulls", "Boats", "Lighthouses", "Fog", "Seals", "Knots", "Charts", "Storms", "Piers", "Nets"]

    // MARK: Tables

    static func inventory(rows: Int = 400) -> [[String]] {
        let items = ["Rope", "Lantern", "Buoy", "Anchor", "Compass", "Oilskin, yellow", "Tin of \"sea biscuits\"", "Chart"]
        var result = [["SKU", "Item", "Aisle", "Qty", "Unit Price", "Supplier", "Last Counted", "Notes"]]
        for index in 0..<rows {
            result.append([
                String(format: "H-%05d", index + 1), items[index % items.count], "\(index % 12 + 1)", "\((index * 37) % 140)",
                String(format: "%.2f", Double((index * 53) % 9000) / 100 + 1), ["North Quay", "Gull & Sons", "Tidewater Ltd."][index % 3],
                String(format: "2026-%02d-%02d", index % 12 + 1, index % 28 + 1), index % 9 == 0 ? "Check\nagain" : "",
            ])
        }
        return result
    }

    static func workbook() -> Data {
        var expenses: [[XLSXWriter.Cell]] = [[.text("Month"), .text("Category"), .text("Amount"), .text("Paid On"), .text("Share"), .text("Reimbursed")]]
        let categories = ["Moorings", "Fuel", "Sails", "Insurance", "Paint"]
        for month in 0..<12 {
            for (c, category) in categories.enumerated() {
                expenses.append([.text(DateFormatter().monthSymbols[month]), .text(category), .number(Double((month + 1) * (c + 3) * 17) + 0.5),
                                 .date(46_023 + Double(month * 30 + c)), .percent(Double(c + 1) / 15), .bool((month + c) % 3 == 0)])
            }
        }
        let summary: [[XLSXWriter.Cell]] = [[.text("Category"), .text("Budget")]] + categories.enumerated().map { [.text($1), .number(Double(($0 + 1) * 1200))] }
        return XLSXWriter.workbook([("Expenses", expenses), ("Summary", summary)])
    }

    // MARK: Word

    static func docx() -> Data {
        func paragraph(_ text: String, style: String? = nil, bold: Bool = false) -> String {
            let properties = style.map { "<w:pPr><w:pStyle w:val=\"\($0)\"/></w:pPr>" } ?? ""
            let run = bold ? "<w:rPr><w:b/></w:rPr>" : ""
            return "<w:p>\(properties)<w:r>\(run)<w:t xml:space=\"preserve\">\(text)</w:t></w:r></w:p>"
        }
        let body = [
            paragraph("Letter from the Harbor", style: "Title"),
            paragraph("Dear reader,"),
            paragraph("The boats are painted, the nets are mended and the gulls are as loud as ever. This letter is a sample Word document generated for the simulator."),
            paragraph("What changed this season", style: "Heading1"),
            paragraph("A new pier light, two moorings, and a tide table pinned by the door.", bold: true),
            paragraph("With best wishes from the quay."),
        ].joined()
        let document = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>"#
            + body + "<w:sectPr><w:pgSz w:w=\"12240\" w:h=\"15840\"/><w:pgMar w:top=\"1440\" w:right=\"1440\" w:bottom=\"1440\" w:left=\"1440\"/></w:sectPr></w:body></w:document>"
        let styles = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><w:styles xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:style w:type="paragraph" w:styleId="Title"><w:name w:val="Title"/><w:rPr><w:sz w:val="48"/></w:rPr></w:style><w:style w:type="paragraph" w:styleId="Heading1"><w:name w:val="heading 1"/><w:rPr><w:b/><w:sz w:val="32"/></w:rPr></w:style></w:styles>"#
        let types = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/><Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/><Override PartName="/word/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.styles+xml"/></Types>"#
        let rels = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/></Relationships>"#
        let documentRels = #"<?xml version="1.0" encoding="UTF-8" standalone="yes"?><Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships"><Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/></Relationships>"#
        return ZipArchive.archive([("[Content_Types].xml", Data(types.utf8)), ("_rels/.rels", Data(rels.utf8)),
                                   ("word/document.xml", Data(document.utf8)), ("word/_rels/document.xml.rels", Data(documentRels.utf8)),
                                   ("word/styles.xml", Data(styles.utf8))])
    }

    // MARK: 3D

    /// A torus (48 × 24 quads) with normals and a material library.
    static func writeTorus(to folder: URL) {
        var obj = "# Generated torus\nmtllib Torus.mtl\no Torus\n"
        let (major, minor, rings, sides) = (1.0, 0.38, 48, 24)
        for ring in 0..<rings {
            let u = Double(ring) / Double(rings) * 2 * .pi
            for side in 0..<sides {
                let v = Double(side) / Double(sides) * 2 * .pi
                let x = (major + minor * cos(v)) * cos(u), y = minor * sin(v), z = (major + minor * cos(v)) * sin(u)
                obj += String(format: "v %.5f %.5f %.5f\n", x, y, z)
                obj += String(format: "vn %.5f %.5f %.5f\n", cos(v) * cos(u), sin(v), cos(v) * sin(u))
            }
        }
        obj += "usemtl Glaze\n"
        for ring in 0..<rings {
            for side in 0..<sides {
                let a = ring * sides + side + 1, b = ((ring + 1) % rings) * sides + side + 1
                let c = ((ring + 1) % rings) * sides + (side + 1) % sides + 1, d = ring * sides + (side + 1) % sides + 1
                obj += "f \(a)//\(a) \(d)//\(d) \(c)//\(c) \(b)//\(b)\n"
            }
        }
        let mtl = "newmtl Glaze\nKd 0.85 0.42 0.28\nKs 0.4 0.4 0.4\nNs 60\n"
        try? obj.write(to: folder.appendingPathComponent("Torus.obj"), atomically: true, encoding: .utf8)
        try? mtl.write(to: folder.appendingPathComponent("Torus.mtl"), atomically: true, encoding: .utf8)
    }

    // MARK: Audio and video

    /// Three seconds of a bell-like chord with a decaying envelope (AAC).
    static func writeTone(to url: URL, seconds: Double = 3) {
        let rate = 44_100.0
        guard let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(rate * seconds)) else { return }
        buffer.frameLength = buffer.frameCapacity
        let samples = buffer.floatChannelData![0]
        for frame in 0..<Int(buffer.frameLength) {
            let t = Double(frame) / rate
            // Three strikes, each decaying.
            let strike = t.truncatingRemainder(dividingBy: 1)
            let envelope = exp(-strike * 4) * (0.6 + 0.4 * sin(t * 1.7))
            let tone = sin(2 * .pi * 523.25 * t) + 0.5 * sin(2 * .pi * 659.25 * t) + 0.3 * sin(2 * .pi * 783.99 * t)
            samples[frame] = Float(tone * envelope * 0.3)
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).m4a")
        do {
            let file = try AVAudioFile(forWriting: temporary, settings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
                                                                          AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 96_000])
            try file.write(from: buffer)
        } catch { return }
        try? FileManager.default.moveItem(at: temporary, to: url)
    }

    /// Two seconds of 320 × 180 H.264: a gradient sliding by, a frame counter.
    static func writeMovie(to url: URL, seconds: Int = 2, fps: Int32 = 30) {
        let size = CGSize(width: 320, height: 180)
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).mov")
        guard let writer = try? AVAssetWriter(outputURL: temporary, fileType: .mov) else { return }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: size.width, AVVideoHeightKey: size.height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: size.width, kCVPixelBufferHeightKey as String: size.height,
        ])
        writer.add(input)
        guard writer.startWriting() else { return }
        writer.startSession(atSourceTime: .zero)
        let frames = seconds * Int(fps)
        for frame in 0..<frames {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            guard let pool = adaptor.pixelBufferPool else { break }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { break }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: Int(size.width), height: Int(size.height),
                                       bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                                       bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
                let phase = CGFloat(frame) / CGFloat(frames)
                let colors = [UIColor(hue: 0.55 + phase * 0.1, saturation: 0.6, brightness: 0.9, alpha: 1).cgColor,
                              UIColor(hue: 0.62 + phase * 0.1, saturation: 0.7, brightness: 0.35, alpha: 1).cgColor] as CFArray
                if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) {
                    context.drawLinearGradient(gradient, start: CGPoint(x: phase * size.width, y: 0), end: CGPoint(x: size.width, y: size.height), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
                }
                context.setFillColor(UIColor(white: 1, alpha: 0.85).cgColor)
                context.fillEllipse(in: CGRect(x: 30 + phase * 220, y: 60, width: 60, height: 60))
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        if writer.status == .completed { try? FileManager.default.moveItem(at: temporary, to: url) }
    }
}
