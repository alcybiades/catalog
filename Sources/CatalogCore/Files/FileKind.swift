import Foundation
import UniformTypeIdentifiers

/// What a file is, for picking its viewer and icon. Adapted from the Mac's
/// `FileKind.classify` (Workspace.swift), which also probes file contents
/// through AppKit/AVFoundation helpers; this version decides by extension
/// and UTType only, so it is cheap enough for every row of a listing and
/// works on files that iCloud hasn't downloaded yet.
///
/// Differences from the Mac: `spreadsheet` is new (CSV, TSV, xlsx, Numbers;
/// the Mac hands those to the system), there is no `wiki` or `videoProject`
/// (a `.cve` is `other` here), and `document` covers Word, Pages and RTF.
public enum FileKind: String, CaseIterable, Codable, Sendable {
    case folder, markdown, text, image, pdf, video, audio, model, spreadsheet, document, other

    public static let markdownExtensions: Set<String> = ["md", "markdown", "mdown", "mkd"]
    public static let textExtensions: Set<String> = ["txt", "text", "json", "yaml", "yml", "toml", "swift", "py", "js", "ts",
                                                      "html", "css", "rb", "go", "rs", "sh", "xml", "log"]
    /// The Mac's `ModelFormat` list.
    public static let modelExtensions: Set<String> = ["obj", "usd", "usda", "usdc", "usdz", "stl", "ply", "abc", "gltf", "glb",
                                                       "blend", "dae", "fbx"]
    public static let spreadsheetExtensions: Set<String> = ["csv", "tsv", "xlsx", "xls", "numbers"]
    /// The Mac's `DocumentFormat` list, plus RTF.
    public static let documentExtensions: Set<String> = ["docx", "docm", "dotx", "doc", "pages", "rtf"]

    /// Classifies by name. `isDirectory` comes from the listing (a Pages
    /// package is a folder on disk but a document here).
    public static func classify(_ url: URL, isDirectory: Bool? = nil) -> FileKind {
        let ext = url.pathExtension.lowercased()
        if documentExtensions.contains(ext) { return .document }
        let directory = isDirectory ?? ((try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true)
        if directory { return ext == "usdz" ? .model : .folder }
        if markdownExtensions.contains(ext) { return .markdown }
        if ext == "txt" || ext == "text" { return .markdown }
        if spreadsheetExtensions.contains(ext) { return .spreadsheet }
        if modelExtensions.contains(ext) { return .model }
        if textExtensions.contains(ext) { return .text }
        guard let type = UTType(filenameExtension: ext) else { return .other }
        if type.conforms(to: .pdf) { return .pdf }
        if type.conforms(to: .image) { return .image }
        if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
        if type.conforms(to: .audio) { return .audio }
        if type.conforms(to: .plainText) { return .text }
        return .other
    }

    /// An SF Symbol for listings.
    public var symbolName: String {
        switch self {
        case .folder: "folder.fill"
        case .markdown: "doc.richtext"
        case .text: "doc.plaintext"
        case .image: "photo"
        case .pdf: "doc.text.image"
        case .video: "film"
        case .audio: "waveform"
        case .model: "cube"
        case .spreadsheet: "tablecells"
        case .document: "doc.text"
        case .other: "doc"
        }
    }
}
