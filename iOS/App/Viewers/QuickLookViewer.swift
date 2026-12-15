import SwiftUI
import QuickLook
import CatalogCore

/// Everything without a native viewer yet: Quick Look, which previews PDFs,
/// movies, audio, USDZ, Office and iWork documents, CSV and more. The
/// viewers engineer replaces it kind by kind through `FileViewerRegistry`.
struct QuickLookViewer: FileViewer {
    static let identifier = "quicklook"
    static let kinds = Set(FileKind.allCases)

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(QuickLookPreview(url: file.url).ignoresSafeArea(edges: .bottom).accessibilityIdentifier("quicklook.viewer"))
    }
}

struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Source { Source(url: url) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            controller.reloadData()
        }
    }

    final class Source: NSObject, QLPreviewControllerDataSource {
        var url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}
