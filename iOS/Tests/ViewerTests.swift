import Foundation
import Testing
import PDFKit
import AVFoundation
import UIKit
import CatalogCore
@testable import CatalogiOS

@Suite struct CodeHighlighterTests {
    private func kinds(_ code: String, _ language: String? = nil) -> [String] {
        CodeHighlighter.segments(code, language: language).map { "\($0.kind.rawValue):\($0.text)" }
    }

    @Test func swiftLike() {
        #expect(kinds("let x = 42 // answer") == ["keyword:let", "plain: x = ", "number:42", "plain: ", "comment:// answer"])
        #expect(kinds("print(\"hi \\\"there\\\"\")") == ["plain:print(", "string:\"hi \\\"there\\\"\"", "plain:)"])
        #expect(kinds("/* a\nb */return") == ["comment:/* a\nb */", "keyword:return"])
    }

    @Test func hashCommentsOnlyWhereTheyAre() {
        #expect(kinds("x = 1 # note", "python") == ["plain:x = ", "number:1", "plain: ", "comment:# note"])
        #expect(kinds("#include <x>", "c").first == "plain:#include <x>")
    }

    @Test func wordsAndApostrophes() {
        #expect(kinds("it's fine") == ["plain:it's fine"])
        #expect(kinds("v2 x_1") == ["plain:v2 x_1"])
        // The text survives whole.
        let code = "func f() {\n  return 'a' + `b` // c\n}"
        #expect(CodeHighlighter.segments(code).map(\.text).joined() == code)
    }
}

@Suite struct WaveformTests {
    @Test func reducerTakesPeaksPerBucket() {
        var reducer = WaveformReducer(buckets: 4, expectedFrames: 8)
        let samples: [Float] = [0.1, -0.5, 0.2, 0.2, 0, 0, -1, 0.25]
        samples.withUnsafeBufferPointer { reducer.add($0) }
        #expect(reducer.finished() == [0.5, 0.2, 0, 1])
    }

    @Test func reducerStretchesAShortStream() {
        var reducer = WaveformReducer(buckets: 4, expectedFrames: 8)
        let samples: [Float] = [1, 0.5, 0.5, 0.25]
        samples.withUnsafeBufferPointer { reducer.add($0) }
        #expect(reducer.finished() == [1, 1, 0.5, 0.5])
    }

    @Test func silenceStaysFlat() {
        var reducer = WaveformReducer(buckets: 3, expectedFrames: 3)
        [Float](repeating: 0, count: 3).withUnsafeBufferPointer { reducer.add($0) }
        #expect(reducer.finished() == [0, 0, 0])
    }

    @Test func computesFromAGeneratedTone() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("wave-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("tone.m4a")
        ViewerFixtures.writeTone(to: url)
        let peaks = try #require(await WaveformCache.compute(url, buckets: 300))
        #expect(peaks.count == 300)
        #expect(peaks.max() == 1)
        // Three strikes a second apart: loud at each start, quieter just before the next.
        #expect(peaks[2] > peaks[95])
        #expect(peaks[102] > peaks[95])
        // Cached: the second call reads it back.
        let first = await WaveformCache.shared.peaks(for: url)
        let second = await WaveformCache.shared.peaks(for: url)
        #expect(first != nil && first == second)
    }
}

@MainActor @Suite struct ViewerModelTests {
    @Test func watcherBumpsOnlyWhenTheFileChanges() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("a.csv")
        try Data("a,b\n".utf8).write(to: url)
        let watcher = FileVersionWatcher(url: url)
        watcher.start()
        try await Task.sleep(for: .milliseconds(200))
        // Callbacks without a change (what iCloud and coordinated reads do) don't reload.
        for _ in 0..<5 { watcher.changed() }
        try await Task.sleep(for: .milliseconds(400))
        #expect(watcher.version == 0)
        // A real change does, once.
        try Data("a,b\n1,2\n".utf8).write(to: url)
        watcher.changed()
        watcher.changed()
        try await Task.sleep(for: .milliseconds(400))
        #expect(watcher.version == 1)
        watcher.changed()
        try await Task.sleep(for: .milliseconds(400))
        #expect(watcher.version == 1)
        watcher.stop()
    }

    @Test func fixturePDFHasPagesAndOutline() throws {
        let document = try #require(PDFDocument(data: ViewerFixtures.pdf(pages: 5)))
        #expect(document.pageCount == 5)
        #expect(document.outlineRoot?.numberOfChildren == 5)
        #expect(document.outlineRoot?.child(at: 2)?.label == "Chapter 2: Boats")
        let items = PDFOutlineItem.flatten(document.outlineRoot!, document: document)
        #expect(items.map(\.page) == [0, 1, 2, 3, 4])
    }

    /// A reload (the file changed) keeps the reader where they were, and
    /// the remembered place brings a reopened file back there.
    @Test func pdfReloadKeepsThePosition() throws {
        let data = ViewerFixtures.pdf(pages: 8)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        let controller = PDFController()
        controller.view.frame = window.bounds
        window.addSubview(controller.view)
        window.isHidden = false
        let defaults = UserDefaults(suiteName: "pdf-\(UUID().uuidString)")!
        controller.defaults = defaults
        controller.memoryKey = "viewer.pdf.test"
        controller.show(try #require(PDFDocument(data: data)), restoring: true)
        controller.view.layoutIfNeeded()
        controller.go(page: 5)
        controller.view.layoutIfNeeded()
        #expect(controller.pageIndex == 5)
        controller.show(try #require(PDFDocument(data: data)), restoring: false)
        controller.view.layoutIfNeeded()
        #expect(controller.pageIndex == 5)
        controller.savePosition()
        let saved = try #require(defaults.array(forKey: "viewer.pdf.test") as? [Double])
        #expect(saved.first == 5)

        let reopened = PDFController()
        reopened.view.frame = window.bounds
        window.addSubview(reopened.view)
        reopened.defaults = defaults
        reopened.memoryKey = "viewer.pdf.test"
        reopened.show(try #require(PDFDocument(data: data)), restoring: true)
        reopened.view.layoutIfNeeded()
        #expect(reopened.pageIndex == 5)
    }

    @Test func fixtureWorkbookAndDocumentParse() throws {
        let reader = try XLSXReader(data: ViewerFixtures.workbook())
        #expect(reader.sheets.map(\.name) == ["Expenses", "Summary"])
        let grid = try reader.grid(reader.sheets[0])
        #expect(grid.rowCount == 61)
        #expect(grid[1, 3] == "2026-01-01")
        let docx = try ZipArchive(data: ViewerFixtures.docx())
        #expect(String(decoding: try docx.data(for: "word/document.xml"), as: UTF8.self).contains("Letter from the Harbor"))
    }

    @Test func spreadsheetPresentationMeasuresColumns() {
        let grid = DelimitedText.parse(Data(DelimitedText.format(ViewerFixtures.inventory(rows: 50)).utf8)).grid
        let sheet = SheetPresentation(grid: grid, firstRowIsHeader: true)
        #expect(sheet.dataRowCount == 50)
        #expect(sheet.header(1) == "Item")
        #expect(sheet.cell(0, 0) == "H-00001")
        #expect(sheet.reference(0, 2) == "C1")
        #expect(sheet.columnWidths.allSatisfy { $0 >= 56 && $0 <= 280 })
        #expect(sheet.columnWidths[1] > sheet.columnWidths[2]) // "Tin of "sea biscuits"" vs aisle numbers
        #expect(SheetGridSource.isNumeric("1,234.50"))
        #expect(SheetGridSource.isNumeric("-3"))
        #expect(!SheetGridSource.isNumeric("H-00001"))
        #expect(!SheetGridSource.isNumeric(""))
    }

    @Test func modelLoaderReadsTheFixtureTorus() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("model-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        ViewerFixtures.writeTorus(to: folder)
        let model = try ModelLoader.load(folder.appendingPathComponent("Torus.obj"))
        #expect(model.vertexCount > 1000)
        #expect(model.triangleCount == 48 * 24 * 2)
        #expect(!model.usesClay)
        #expect(model.dependencies.map(\.lastPathComponent) == ["Torus.mtl"])
        let stage = ModelStage(model: model, style: .viewer)
        #expect(abs(stage.size.x - 2.76) < 0.01)
        #expect(ModelController.status(stage).first == "Wavefront OBJ")
        #expect(throws: ModelError.self) { try ModelLoader.load(folder.appendingPathComponent("Torus.mtl"), as: .obj) }
    }

    @Test func videoInfoFromAGeneratedMovie() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("video-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("clip.mov")
        await Task.detached { ViewerFixtures.writeMovie(to: url, seconds: 1) }.value
        let info = try await VideoInfo.load(AVURLAsset(url: url))
        #expect(info.size == CGSize(width: 320, height: 180))
        #expect(abs(info.duration - 1) < 0.1)
        #expect(info.codecs == ["H.264"])
        #expect(info.parts.contains("30 fps"))
    }
}
