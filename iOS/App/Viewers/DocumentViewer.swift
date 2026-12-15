import SwiftUI
import QuickLook
import UniformTypeIdentifiers
import CatalogCore

/// Word, Pages, RTF, Keynote / PowerPoint, Numbers and legacy Excel:
/// Quick Look's rendering, embedded in a card on the theme's background
/// under a header with the file's kind, size and date, rather than as a
/// bare preview. Share and "Open in…" come from the host's menu (and the
/// header's button). Refreshes when the file's version changes.
struct DocumentViewer: FileViewer {
    static let identifier = "document"
    static let kinds: Set<FileKind> = [.document, .spreadsheet, .other]

    static func canOpen(_ file: OpenedFile) -> Bool {
        switch file.kind {
        case .document: return true
        case .spreadsheet: return !SpreadsheetViewer.canOpen(file)
        default:
            // Presentations and other office files Quick Look renders.
            guard let type = UTType(filenameExtension: file.url.pathExtension.lowercased()) else { return false }
            return type.conforms(to: .presentation) || type.conforms(to: .spreadsheet) || type.conforms(to: .rtfd)
        }
    }

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(DocumentFileView(file: file))
    }
}

struct DocumentFileView: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @State private var watcher: FileVersionWatcher
    @State private var opener = DocumentOpener()

    init(file: OpenedFile) {
        self.file = file
        _watcher = State(initialValue: FileVersionWatcher(url: file.url))
    }

    var body: some View {
        VStack(spacing: 12) {
            header
            QuickLookPreview(url: file.url, version: watcher.version)
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(theme.hairline, lineWidth: 1))
                .shadow(color: .black.opacity(theme.palette.isDark ? 0.35 : 0.12), radius: 10, y: 3)
                .accessibilityIdentifier("document.preview")
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 8)
        .watching(watcher)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("document.viewer")
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: Self.symbol(for: file.url))
                .font(.title2)
                .foregroundStyle(theme.accent)
                .frame(width: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.kindName(for: file.url)).font(theme.interface(.subheadline, weight: .semibold)).foregroundStyle(theme.foreground)
                Text(details).font(theme.interface(.caption)).foregroundStyle(theme.secondary).lineLimit(1)
            }
            Spacer()
            Button { opener.openIn(file.url) } label: {
                Label("Open in…", systemImage: "arrow.up.forward.app").font(theme.interface(.footnote, weight: .semibold))
            }
            .buttonStyle(.glass)
            .accessibilityIdentifier("document.openIn")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(theme.fill, in: RoundedRectangle(cornerRadius: 14))
        .id(watcher.version)
    }

    private var details: String {
        var parts = [ViewerFormat.size(of: file.url)]
        if let date = FileVersion.of(file.url)?.modified { parts.append("Modified " + date.formatted(.relative(presentation: .named))) }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    static func kindName(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "docx", "docm", "dotx", "doc": "Word Document"
        case "pages": "Pages Document"
        case "rtf", "rtfd": "Rich Text Document"
        case "numbers": "Numbers Spreadsheet"
        case "xls": "Excel Spreadsheet"
        case "key": "Keynote Presentation"
        case "ppt", "pptx": "PowerPoint Presentation"
        default: UTType(filenameExtension: url.pathExtension)?.localizedDescription?.capitalized ?? "Document"
        }
    }

    static func symbol(for url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "numbers", "xls": "tablecells"
        case "key", "ppt", "pptx": "rectangle.on.rectangle"
        default: "doc.richtext"
        }
    }
}
