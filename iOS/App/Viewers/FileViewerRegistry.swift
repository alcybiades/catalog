import SwiftUI
import CatalogCore

/// A file the Files section opens: where it is, what kind it is, and the
/// folder scope it belongs to.
struct OpenedFile: Hashable {
    let url: URL
    let scope: FileScope
    var kind: FileKind { FileKind.classify(url) }
    var name: String { url.lastPathComponent }
    var relativePath: String { scope.relativePath(of: url) }
}

/// A viewer for some kinds of file (see docs/ios-viewers.md). To add one:
///
/// 1. Write a type conforming to `FileViewer` in `iOS/App/Viewers/`.
/// 2. Add it to `FileViewerRegistry.viewers` (one line).
///
/// The host (`FileViewerHost`) has already made sure the file is on the
/// device (downloaded from iCloud) before `makeView` is called, and keeps
/// the navigation bar and title; the viewer owns everything below it.
/// Viewers that write should go through `CoordinatedFiles` and watch the
/// file with `FilePresenter`, as `MarkdownViewer` does; read-only viewers
/// reload through `FileVersionWatcher`, which ignores presenter callbacks
/// that don't change the file. The host adds the share / "Open in…" menu.
@MainActor protocol FileViewer {
    /// A stable name, for logs and tests ("markdown", "image", "quicklook").
    static var identifier: String { get }
    /// The kinds it opens.
    static var kinds: Set<FileKind> { get }
    /// A narrower check for files of those kinds (e.g. only some extensions).
    static func canOpen(_ file: OpenedFile) -> Bool
    static func makeView(for file: OpenedFile) -> AnyView
}

extension FileViewer {
    static func canOpen(_ file: OpenedFile) -> Bool { true }
}

@MainActor enum FileViewerRegistry {
    /// Checked in order; the first that opens a file wins, and anything no
    /// viewer claims falls back to Quick Look.
    static var viewers: [any FileViewer.Type] = [
        MarkdownViewer.self,
        ImageViewer.self,
        PDFViewer.self,
        VideoViewer.self,
        AudioViewer.self,
        ModelViewer.self,
        SpreadsheetViewer.self,
        DocumentViewer.self,
    ]

    static let fallback: any FileViewer.Type = QuickLookViewer.self

    static func viewer(for file: OpenedFile) -> any FileViewer.Type {
        let kind = file.kind
        return viewers.first { $0.kinds.contains(kind) && $0.canOpen(file) } ?? fallback
    }
}

/// Opens a file: downloads it from iCloud first if needed (with progress),
/// then shows the registered viewer.
struct FileViewerHost: View {
    let file: OpenedFile
    @Environment(\.theme) private var theme
    @State private var state: LoadState = .checking

    enum LoadState: Equatable { case checking, downloading, ready, failed(String) }

    var body: some View {
        Group {
            switch state {
            case .checking:
                Color.clear
            case .downloading:
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Downloading from iCloud…").font(theme.interface(.callout)).foregroundStyle(theme.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready:
                FileViewerRegistry.viewer(for: file).makeView(for: file)
            case .failed(let message):
                ContentUnavailableView("Can’t Open “\(file.name)”", systemImage: "exclamationmark.triangle", description: Text(message))
            }
        }
        .navigationTitle(file.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            // Share and "Open in…" for every viewer.
            if state == .ready {
                ToolbarItem(placement: .topBarTrailing) { FileActionsMenu(url: file.url) }
            }
        }
        .task(id: file.url) { await prepare() }
    }

    private func prepare() async {
        let url = file.url
        let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        let needsDownload = values?.isUbiquitousItem == true && values?.ubiquitousItemDownloadingStatus != .current
            || !FileManager.default.fileExists(atPath: url.path)
        if needsDownload { state = .downloading }
        let result = await Task.detached(priority: .userInitiated) { Result { try CoordinatedFiles.ensureDownloaded(url) } }.value
        switch result {
        case .success:
            state = FileManager.default.fileExists(atPath: url.path) ? .ready : .failed("The file isn’t there anymore.")
        case .failure(let error):
            state = .failed(error.localizedDescription)
        }
    }
}
