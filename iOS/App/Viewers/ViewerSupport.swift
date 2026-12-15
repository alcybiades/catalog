import SwiftUI
import UIKit
import AVFoundation
import CatalogCore

/// What identifies one version of a file on disk: its modification date,
/// size and file identity. Presenter callbacks fire for many reasons
/// (attribute reads, iCloud metadata, a coordinated read by another
/// process), so viewers reload only when this changes. (The Mac's PDF view
/// reloaded on every callback once and looped.)
struct FileVersion: Equatable, Sendable {
    var modified: Date?
    var size: Int?
    var identity: Int?

    static func of(_ url: URL) -> FileVersion? {
        var url = url
        url.removeAllCachedResourceValues()
        guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .totalFileSizeKey, .fileResourceIdentifierKey, .isDirectoryKey])
        else { return nil }
        // A package (a .pages folder) reports no size: its date stands in.
        let identity = (values.fileResourceIdentifier as? NSObject)?.hash
        return FileVersion(modified: values.contentModificationDate, size: values.fileSize ?? values.totalFileSize, identity: identity)
    }
}

/// Watches one file and bumps `version` only when its `FileVersion`
/// changes (debounced, read off the main thread). Viewers key their load
/// on it: `.task(id: watcher.version) { … }`.
@MainActor @Observable
final class FileVersionWatcher {
    /// Starts at 0; each real change adds one.
    private(set) var version = 0
    /// Presenter callbacks seen, for tests and logs.
    @ObservationIgnored private(set) var callbacks = 0
    @ObservationIgnored private var current: FileVersion?
    @ObservationIgnored private var presenter: FilePresenter?
    @ObservationIgnored private var pending: Task<Void, Never>?
    let url: URL

    init(url: URL) {
        self.url = url
    }

    func start() {
        guard presenter == nil else { return }
        let url = url
        Task {
            let version = await Task.detached(priority: .utility) { FileVersion.of(url) }.value
            if current == nil { current = version }
        }
        presenter = FilePresenter(url: url) { [weak self] in self?.changed() }
    }

    func stop() {
        presenter?.stop()
        presenter = nil
        pending?.cancel()
        pending = nil
    }

    /// Checks now (also what a presenter callback does, after a pause).
    func changed() {
        callbacks += 1
        pending?.cancel()
        let url = url
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let latest = await Task.detached(priority: .utility) { FileVersion.of(url) }.value
            guard let self, !Task.isCancelled, let latest else { return }
            if latest != self.current {
                self.current = latest
                self.version += 1
            }
            ViewerFixtures.MainThreadWatchdog.log("watch \(url.lastPathComponent): callback \(self.callbacks), version \(self.version)")
        }
    }
}

/// A view modifier that owns a watcher for the view's lifetime.
struct WatchesFile: ViewModifier {
    let watcher: FileVersionWatcher
    func body(content: Content) -> some View {
        content
            .onAppear { watcher.start() }
            .onDisappear { watcher.stop() }
    }
}

extension View {
    func watching(_ watcher: FileVersionWatcher) -> some View { modifier(WatchesFile(watcher: watcher)) }
}

// MARK: - Share and Open In

/// The share / "Open in…" menu every viewer gets in its navigation bar
/// (from `FileViewerHost`): the share sheet, and the system's list of apps
/// that open the file.
struct FileActionsMenu: View {
    let url: URL
    @State private var opener = DocumentOpener()

    var body: some View {
        Menu {
            ShareLink(item: url) { Label("Share…", systemImage: "square.and.arrow.up") }
            Button { opener.openIn(url) } label: { Label("Open in…", systemImage: "arrow.up.forward.app") }
                .accessibilityIdentifier("viewer.openIn")
        } label: {
            Image(systemName: "square.and.arrow.up")
        }
        .accessibilityLabel("Share")
        .accessibilityIdentifier("viewer.share")
    }
}

/// `UIDocumentInteractionController`'s "Open in…" menu, shown from the
/// key window's top view controller.
@MainActor final class DocumentOpener: NSObject, @preconcurrency UIDocumentInteractionControllerDelegate {
    private var controller: UIDocumentInteractionController?

    func openIn(_ url: URL) {
        guard let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
            .flatMap(\.windows).first(where: \.isKeyWindow), let root = window.rootViewController else { return }
        var top = root
        while let presented = top.presentedViewController { top = presented }
        let controller = UIDocumentInteractionController(url: url)
        controller.delegate = self
        self.controller = controller
        let anchor = CGRect(x: top.view.bounds.maxX - 44, y: top.view.safeAreaInsets.top, width: 1, height: 1)
        if !controller.presentOpenInMenu(from: anchor, in: top.view, animated: true) {
            // Nothing claims it: the options menu still offers Share and Save.
            controller.presentOptionsMenu(from: anchor, in: top.view, animated: true)
        }
    }

    func documentInteractionControllerDidDismissOpenInMenu(_ controller: UIDocumentInteractionController) {
        self.controller = nil
    }
}

// MARK: - Small shared pieces

/// A glass capsule for floating viewer chrome (page numbers, transport).
struct ViewerCapsule<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .glassEffect(.regular, in: Capsule())
    }
}

/// A line of facts under a viewer ("1920 × 1080 · 0:42 · H.264 · 12 MB").
struct ViewerMetadataLine: View {
    let parts: [String]
    @Environment(\.theme) private var theme
    var body: some View {
        Text(parts.filter { !$0.isEmpty }.joined(separator: " · "))
            .font(theme.interface(.footnote))
            .foregroundStyle(theme.secondary)
            .lineLimit(2)
            .multilineTextAlignment(.center)
            .accessibilityIdentifier("viewer.metadata")
    }
}

enum ViewerFormat {
    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "–:––" }
        let total = Int(seconds.rounded(.down))
        let (h, m, s) = (total / 3600, total / 60 % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    static func size(of url: URL) -> String {
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return "" }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func fourCC(_ code: FourCharCode) -> String {
        switch code {
        case kCMVideoCodecType_H264: return "H.264"
        case kCMVideoCodecType_HEVC: return "HEVC"
        case kCMVideoCodecType_AppleProRes422, kCMVideoCodecType_AppleProRes4444, kCMVideoCodecType_AppleProRes422HQ: return "ProRes"
        case kAudioFormatMPEG4AAC: return "AAC"
        case kAudioFormatLinearPCM: return "PCM"
        case kAudioFormatAppleLossless: return "ALAC"
        case kAudioFormatMPEGLayer3: return "MP3"
        case kAudioFormatFLAC: return "FLAC"
        case kAudioFormatOpus: return "Opus"
        default:
            let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
            return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
        }
    }
}

/// Per-file viewer state that survives closing the file (a PDF's page),
/// in the app's defaults (an isolated suite in test mode).
enum ViewerMemory {
    static func key(_ kind: String, _ file: OpenedFile) -> String { "viewer.\(kind).\(file.relativePath)" }
}
