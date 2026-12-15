import SwiftUI
import QuickLook
import CatalogCore

/// Anything no native viewer claims: Quick Look, which previews many
/// formats (archives, code, fonts, …). Office and iWork files have their
/// own styled viewer (`DocumentViewer`), which embeds the same preview.
struct QuickLookViewer: FileViewer {
    static let identifier = "quicklook"
    static let kinds = Set(FileKind.allCases)

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(QuickLookPreview(url: file.url).ignoresSafeArea(edges: .bottom).accessibilityIdentifier("quicklook.viewer"))
    }
}

/// `QLPreviewController` embedded as a child (no modal, no bars of its
/// own). Bumping `version` refreshes the preview after the file changes.
struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL
    var version = 0

    func makeCoordinator() -> Source { Source(url: url, version: version) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            context.coordinator.version = version
            controller.reloadData()
        } else if context.coordinator.version != version {
            context.coordinator.version = version
            controller.refreshCurrentPreviewItem()
        }
    }

    final class Source: NSObject, QLPreviewControllerDataSource {
        var url: URL
        var version: Int
        init(url: URL, version: Int) {
            self.url = url
            self.version = version
        }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
