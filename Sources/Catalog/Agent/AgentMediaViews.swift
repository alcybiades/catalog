import SwiftUI
import AppKit
import AVKit
import PDFKit
import UniformTypeIdentifiers

/// The media under a message or tool step: one large preview, or a row of
/// tiles. Clicking one opens the lightbox over the window.
struct AgentMediaStrip: View {
    let media: [AgentMedia]
    /// Opens the lightbox at this item.
    let open: (AgentMedia) -> Void

    var body: some View {
        if media.count == 1, let only = media.first {
            AgentMediaThumbnail(media: only, size: nil, open: open)
                .frame(maxWidth: 320, alignment: .leading)
        } else {
            ScrollView(.horizontal) {
                HStack(spacing: 8) {
                    ForEach(media) { item in
                        AgentMediaThumbnail(media: item, size: 112, open: open)
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }
}

/// A rounded card that fades the picture in once it's loaded, with a
/// placeholder until then. `size` makes a square tile; nil keeps the aspect.
struct AgentMediaThumbnail: View {
    let media: AgentMedia
    let size: CGFloat?
    let open: (AgentMedia) -> Void

    @State private var image: CGImage?
    @State private var failed = false
    @State private var hovering = false

    private var aspect: CGFloat {
        guard let image, image.height > 0 else { return 4.0 / 3.0 }
        return min(max(CGFloat(image.width) / CGFloat(image.height), 0.5), 2.4)
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        Button { open(media) } label: {
            ZStack {
                shape.fill(WikiTheme.wash.opacity(0.06))
                if let image {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .interpolation(.high)
                        // A page shows whole; a photo fills its tile.
                        .aspectRatio(contentMode: media.kind == .pdf || media.kind == .model || media.kind == .document ? .fit : .fill)
                        .transition(.opacity)
                } else if failed {
                    VStack(spacing: 6) {
                        Image(systemName: media.kind == .video ? "film" : media.kind == .audio ? "waveform" : media.kind == .pdf ? "doc.richtext" : media.kind == .model ? "cube"
                              : media.kind == .document ? "doc.text" : "photo")
                            .font(.system(size: 20, weight: .light))
                        Text(media.url.lastPathComponent.isEmpty ? (media.url.host() ?? "") : media.url.lastPathComponent)
                            .font(WikiTheme.interface(size: 10.5))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 8)
                    }
                    .foregroundStyle(WikiTheme.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
                if media.kind == .video || media.kind == .audio {
                    Image(systemName: "play.fill")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(.black.opacity(0.45), in: Circle())
                }
            }
            .frame(width: size, height: size)
            .aspectRatio(size == nil ? aspect : 1, contentMode: .fit)
            .frame(maxHeight: size == nil ? 240 : nil)
            .clipShape(shape)
            .overlay(alignment: .bottomLeading) {
                if media.kind == .pdf || media.kind == .model || media.kind == .document, image != nil {
                    // A page could be an image of one: say it's a PDF (or a model, or a document).
                    Text(media.kind == .model ? "3D" : media.kind == .document
                         ? (DocumentFormat(url: media.url)?.badge ?? "DOC") : "PDF")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6).padding(.vertical, 2.5)
                        .background(.black.opacity(0.5), in: Capsule())
                        .padding(7)
                }
            }
            .overlay(shape.strokeBorder(WikiTheme.hairline, lineWidth: 1))
            .overlay(shape.strokeBorder(WikiTheme.foreground.opacity(hovering ? 0.18 : 0), lineWidth: 1))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .help(media.url.isFileURL ? media.url.path : media.url.absoluteString)
        .contextMenu { AgentMediaMenu(media: media) }
        .task(id: media.id) {
            let pixels = Int((size ?? 320) * (NSScreen.main?.backingScaleFactor ?? 2))
            let loaded = await AgentMediaLoader.shared.thumbnail(media, pixels: min(1024, pixels))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.3)) {
                image = loaded
                failed = loaded == nil
            }
        }
    }
}

/// Open, reveal, save, and copy, for a thumbnail or the lightbox.
struct AgentMediaMenu: View {
    let media: AgentMedia

    var body: some View {
        Button("Open", systemImage: "arrow.up.forward.app") { AgentMediaActions.open(media) }
        Button("Show in Finder", systemImage: "folder") { AgentMediaActions.reveal(media) }
        Button("Save As…", systemImage: "square.and.arrow.down") { AgentMediaActions.save(media) }
        Divider()
        Button(media.url.isFileURL ? "Copy Path" : "Copy Link", systemImage: "link") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(media.url.isFileURL ? media.url.path : media.url.absoluteString, forType: .string)
        }
    }
}

@MainActor
enum AgentMediaActions {
    static func open(_ media: AgentMedia) {
        Task {
            if let file = await AgentMediaLoader.shared.localFile(media) { NSWorkspace.shared.open(file) }
            else { NSWorkspace.shared.open(media.url) }
        }
    }

    static func reveal(_ media: AgentMedia) {
        Task {
            guard let file = await AgentMediaLoader.shared.localFile(media) else { NSSound.beep(); return }
            NSWorkspace.shared.activateFileViewerSelecting([file])
        }
    }

    static func save(_ media: AgentMedia) {
        Task {
            guard let file = await AgentMediaLoader.shared.localFile(media) else { NSSound.beep(); return }
            let panel = NSSavePanel()
            panel.nameFieldStringValue = media.url.lastPathComponent.isEmpty ? file.lastPathComponent : media.url.lastPathComponent
            if let type = UTType(filenameExtension: file.pathExtension) { panel.allowedContentTypes = [type] }
            panel.canCreateDirectories = true
            let window = NSApp.keyWindow
            let handler: (NSApplication.ModalResponse) -> Void = { response in
                guard response == .OK, let target = panel.url else { return }
                try? FileManager.default.removeItem(at: target)
                do { try FileManager.default.copyItem(at: file, to: target) } catch { NSSound.beep() }
            }
            if let window { panel.beginSheetModal(for: window, completionHandler: handler) } else { handler(panel.runModal()) }
        }
    }
}

// MARK: - Lightbox

/// The conversation's media, large, over the window: images fit and zoom
/// (pinch, scroll with ⌘, double-click), videos play with controls, PDFs
/// scroll through their pages and zoom. Escape
/// or a click outside closes it; the arrow keys step through the media.
@MainActor
final class AgentLightbox {
    private static var current: AgentLightbox?
    private let panel: LightboxPanel
    private let model: Model

    @Observable final class Model {
        var media: [AgentMedia]
        var index: Int
        init(media: [AgentMedia], index: Int) { self.media = media; self.index = index }
        var item: AgentMedia { media[index] }
    }

    static func show(_ media: [AgentMedia], at item: AgentMedia, over window: NSWindow?) {
        guard !media.isEmpty else { return }
        current?.close()
        let index = media.firstIndex(of: item) ?? 0
        current = AgentLightbox(media: media, index: index, window: window ?? NSApp.keyWindow ?? NSApp.mainWindow)
    }

    static func dismiss() { current?.close() }

    private init(media: [AgentMedia], index: Int, window: NSWindow?) {
        model = Model(media: media, index: index)
        let frame = window?.frame ?? NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1000, height: 700)
        panel = LightboxPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.level = window?.level ?? .normal
        panel.collectionBehavior = [.fullScreenAuxiliary, .moveToActiveSpace]
        let model = model
        panel.onKey = { [weak self] key in self?.handle(key) ?? false }
        let host = NSHostingView(rootView: LightboxView(model: model, close: { AgentLightbox.dismiss() }, step: { [weak self] in self?.step($0) }))
        host.frame = NSRect(origin: .zero, size: frame.size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        if let window { window.addChildWindow(panel, ordered: .above) }
        if AppState.isTesting { panel.orderFront(nil) } else { panel.makeKeyAndOrderFront(nil) }
        AgentMediaLoader.log("lightbox open \(index + 1)/\(media.count) \(model.item.kind.rawValue) \(model.item.url.lastPathComponent) frame=\(Int(frame.width))x\(Int(frame.height))")
    }

    private func handle(_ key: LightboxPanel.Key) -> Bool {
        switch key {
        case .escape: close()
        case .left: step(-1)
        case .right: step(1)
        }
        return true
    }

    private func step(_ delta: Int) {
        let next = model.index + delta
        guard model.media.indices.contains(next) else { NSSound.beep(); return }
        model.index = next
        AgentMediaLoader.log("lightbox show \(next + 1)/\(model.media.count) \(model.item.kind.rawValue) \(model.item.url.lastPathComponent)")
    }

    private func close() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.contentView = nil
        if Self.current === self { Self.current = nil }
        AgentMediaLoader.log("lightbox close")
    }
}

final class LightboxPanel: NSPanel {
    enum Key { case escape, left, right }
    var onKey: ((Key) -> Bool)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        switch event.keyCode {
        case 53: if onKey?(.escape) == true { return }
        case 123: if onKey?(.left) == true { return }
        case 124: if onKey?(.right) == true { return }
        default: break
        }
        super.keyDown(with: event)
    }

    override func cancelOperation(_ sender: Any?) { _ = onKey?(.escape) }
}

private struct LightboxView: View {
    let model: AgentLightbox.Model
    let close: () -> Void
    let step: (Int) -> Void
    @State private var file: URL?
    @State private var loading = true

    var body: some View {
        let item = model.item
        ZStack {
            // A click on the backdrop (outside the media) closes.
            Rectangle().fill(.black.opacity(0.78)).ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture(perform: close)
            Group {
                if let file {
                    switch item.kind {
                    case .image: ZoomableImage(url: file)
                    case .video: VideoPlayerView(url: file)
                    case .audio: LightboxAudio(media: item, url: file)
                    case .pdf: LightboxPDF(url: file)
                    case .model: LightboxModel(url: file)
                    case .document: LightboxDocument(url: file)
                    }
                } else if loading {
                    ProgressView().controlSize(.large).tint(.white)
                } else {
                    VStack(spacing: 10) {
                        Image(systemName: "exclamationmark.triangle").font(.system(size: 26, weight: .light))
                        Text("Couldn’t load \(item.url.lastPathComponent)").font(WikiTheme.interface(size: 13))
                    }
                    .foregroundStyle(.white.opacity(0.8))
                }
            }
            .padding(.horizontal, 72)
            .padding(.top, 64)
            .padding(.bottom, 76)
            VStack {
                HStack(spacing: 8) {
                    Spacer()
                    chromeButton("arrow.up.forward.app", help: "Open") { AgentMediaActions.open(item) }
                    chromeButton("folder", help: "Show in Finder") { AgentMediaActions.reveal(item) }
                    chromeButton("square.and.arrow.down", help: "Save As…") { AgentMediaActions.save(item) }
                    chromeButton("xmark", help: "Close (Esc)", action: close)
                }
                Spacer()
                if model.media.count > 1 {
                    Text("\(model.index + 1) of \(model.media.count)")
                        .font(WikiTheme.interface(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .glassEffect(.regular, in: Capsule())
                }
            }
            .padding(20)
            if model.media.count > 1 {
                HStack {
                    chromeButton("chevron.left", help: "Previous (←)") { step(-1) }.opacity(model.index > 0 ? 1 : 0.35)
                    Spacer()
                    chromeButton("chevron.right", help: "Next (→)") { step(1) }.opacity(model.index < model.media.count - 1 ? 1 : 0.35)
                }
                .padding(.horizontal, 20)
            }
        }
        .environment(\.colorScheme, .dark)
        .task(id: item.id) {
            file = nil
            loading = true
            let local = await AgentMediaLoader.shared.localFile(item)
            guard !Task.isCancelled else { return }
            file = local
            loading = false
        }
    }

    private func chromeButton(_ symbol: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .contentShape(Circle())
                .glassEffect(.regular.interactive(), in: Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }
}

/// An image that fits the space and zooms with pinch, ⌘-scroll, or a
/// double-click; GIFs animate.
private struct ZoomableImage: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.allowsMagnification = true
        scroll.minMagnification = 1
        scroll.maxMagnification = 8
        let clip = CenteringClipView()
        clip.drawsBackground = false
        scroll.contentView = clip
        let imageView = DoubleClickImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.animates = true
        imageView.isEditable = false
        imageView.onDoubleClick = { [weak scroll] point in
            guard let scroll else { return }
            if scroll.magnification > 1.01 { scroll.animator().magnification = 1 }
            else { scroll.animator().setMagnification(2.5, centeredAt: point) }
        }
        scroll.documentView = imageView
        context.coordinator.load(url, into: imageView, scroll: scroll)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let imageView = scroll.documentView as? NSImageView else { return }
        if context.coordinator.url != url { scroll.magnification = 1; context.coordinator.load(url, into: imageView, scroll: scroll) }
        imageView.frame = NSRect(origin: .zero, size: scroll.contentSize)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var url: URL?
        func load(_ url: URL, into imageView: NSImageView, scroll: NSScrollView) {
            self.url = url
            imageView.image = nil
            Task.detached(priority: .userInitiated) {
                let image = NSImage(contentsOf: url)
                await MainActor.run {
                    guard self.url == url else { return }
                    imageView.image = image
                    imageView.frame = NSRect(origin: .zero, size: scroll.contentSize)
                    AgentMediaLoader.log("lightbox image \(image.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "failed") fit=\(Int(scroll.contentSize.width))x\(Int(scroll.contentSize.height))")
                }
            }
        }
    }
}

/// A PDF, scrolling through its pages fit to the width; pinch or ⌘-scroll
/// zooms. It reads off the main thread and says so when it can't show the file.
private struct LightboxPDF: View {
    let url: URL
    @State private var document: PDFDocument?
    @State private var problem: String?

    var body: some View {
        Group {
            if let document {
                LightboxPDFView(document: document)
            } else if let problem {
                VStack(spacing: 10) {
                    Image(systemName: "lock.doc").font(.system(size: 26, weight: .light))
                    Text(problem).font(WikiTheme.interface(size: 13)).multilineTextAlignment(.center)
                    Button("Open in Default App") { NSWorkspace.shared.open(url) }.buttonStyle(.glass)
                }
                .foregroundStyle(.white.opacity(0.85))
            } else {
                ProgressView().controlSize(.large).tint(.white)
            }
        }
        .task(id: url) {
            document = nil
            problem = nil
            let loaded = await Task.detached(priority: .userInitiated) { PDFDocument(url: url).map(SendableBox.init) }.value?.value
            guard !Task.isCancelled else { return }
            if let loaded, loaded.isLocked {
                problem = "“\(url.lastPathComponent)” is protected by a password."
            } else if let loaded, loaded.pageCount > 0 {
                document = loaded
            } else {
                problem = "“\(url.lastPathComponent)” can’t be opened."
            }
            AgentMediaLoader.log("lightbox pdf \(loaded.map { "\($0.pageCount) pages\($0.isLocked ? " locked" : "")" } ?? "failed") \(url.lastPathComponent)")
        }
    }
}

private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private struct LightboxPDFView: NSViewRepresentable {
    let document: PDFDocument

    func makeNSView(context: Context) -> LightboxPDFNSView {
        let view = LightboxPDFNSView()
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 8, left: 0, bottom: 8, right: 0)
        view.maxScaleFactor = 8
        view.pending = document
        return view
    }

    func updateNSView(_ view: LightboxPDFNSView, context: Context) {
        if view.document !== document, view.pending !== document { view.pending = document; view.needsLayout = true }
    }
}

/// Takes its document once it has a size, so PDFKit fits the pages to
/// that width rather than to an empty frame; draws no backdrop of its own.
final class LightboxPDFNSView: PDFView {
    var pending: PDFDocument?
    override func layout() {
        super.layout()
        guard let document = pending, bounds.width > 0, bounds.height > 0 else { return }
        pending = nil
        self.document = document
        autoScales = true
        backgroundColor = .clear
        for scroll in CatalogPDFView.scrollViews(in: self) {
            scroll.drawsBackground = false
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        }
        // Start at the first page's top.
        layoutDocumentView()
        if let documentView {
            documentView.scroll(NSPoint(x: 0, y: documentView.isFlipped ? 0 : documentView.bounds.maxY))
        }
    }
}

/// A 3D model in the interactive viewport: drag to orbit, scroll or
/// pinch to zoom, double-click to frame it.
private struct LightboxModel: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> ModelPane {
        let pane = ModelPane(chrome: .lightbox)
        pane.wantsLayer = true
        pane.layer?.cornerRadius = 12
        pane.layer?.masksToBounds = true
        pane.show(url)
        return pane
    }

    func updateNSView(_ pane: ModelPane, context: Context) {
        if pane.url != url { pane.show(url) }
    }

    static func dismantleNSView(_ pane: ModelPane, coordinator: ()) { pane.suspend() }
}

/// A Word or Pages document through Quick Look, read-only.
private struct LightboxDocument: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> DocumentPane {
        let pane = DocumentPane(chrome: .lightbox)
        pane.wantsLayer = true
        pane.layer?.cornerRadius = 12
        pane.layer?.masksToBounds = true
        pane.show(url)
        return pane
    }

    func updateNSView(_ pane: DocumentPane, context: Context) {
        if pane.url != url { pane.show(url) }
    }

    static func dismantleNSView(_ pane: DocumentPane, coordinator: ()) { pane.suspend() }
}

private final class DoubleClickImageView: NSImageView {
    var onDoubleClick: ((NSPoint) -> Void)?
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onDoubleClick?(convert(event.locationInWindow, from: nil)) } else { super.mouseDown(with: event) }
    }
}

/// Keeps the zoomed-out image centered.
private final class CenteringClipView: NSClipView {
    override func constrainBoundsRect(_ proposedBounds: NSRect) -> NSRect {
        var rect = super.constrainBoundsRect(proposedBounds)
        guard let document = documentView else { return rect }
        if rect.width > document.frame.width { rect.origin.x = (document.frame.width - rect.width) / 2 }
        if rect.height > document.frame.height { rect.origin.y = (document.frame.height - rect.height) / 2 }
        return rect
    }
}

/// An audio file: its cover art (or waveform) above AVKit's inline
/// controls; formats AVFoundation can't play offer another app.
private struct LightboxAudio: View {
    let media: AgentMedia
    let url: URL
    @State private var picture: CGImage?
    @State private var playable: Bool?

    var body: some View {
        VStack(spacing: 18) {
            if let picture {
                Image(decorative: picture, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 420, maxHeight: 420)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            } else {
                Image(systemName: "waveform").font(.system(size: 56, weight: .light)).foregroundStyle(.white.opacity(0.7))
            }
            Text(url.lastPathComponent).font(WikiTheme.interface(size: 13, weight: .medium)).foregroundStyle(.white.opacity(0.85))
            if playable == false {
                Text("This audio file’s format can’t play here.").font(WikiTheme.interface(size: 13)).foregroundStyle(.white.opacity(0.8))
                Button("Open in Default App") { NSWorkspace.shared.open(url) }.buttonStyle(.glass)
            } else {
                PlayerRepresentable(url: url).frame(maxWidth: 520).frame(height: 64)
            }
        }
        .task(id: url) {
            let ok = (try? await AVURLAsset(url: url).load(.isPlayable)) ?? false
            playable = ok
            AgentMediaLoader.log("lightbox audio playable=\(ok) \(url.lastPathComponent)")
            picture = await AgentMediaLoader.shared.thumbnail(media, pixels: 840)
        }
    }
}

/// AVKit's player with inline controls; formats AVFoundation can't play
/// (most WebM) offer to open in another app.
private struct VideoPlayerView: View {
    let url: URL
    @State private var playable: Bool?

    var body: some View {
        Group {
            if playable == false {
                VStack(spacing: 12) {
                    Image(systemName: "film").font(.system(size: 28, weight: .light))
                    Text("This video’s format can’t play here.").font(WikiTheme.interface(size: 13))
                    Button("Open in Default App") { NSWorkspace.shared.open(url) }
                        .buttonStyle(.glass)
                }
                .foregroundStyle(.white.opacity(0.85))
            } else {
                PlayerRepresentable(url: url)
            }
        }
        .task(id: url) {
            let asset = AVURLAsset(url: url)
            let ok = (try? await asset.load(.isPlayable)) ?? false
            playable = ok
            AgentMediaLoader.log("lightbox video playable=\(ok) \(url.lastPathComponent)")
        }
    }
}

private struct PlayerRepresentable: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.showsFullScreenToggleButton = true
        view.videoGravity = .resizeAspect
        view.player = AVPlayer(url: url)
        if !AppState.isTesting { view.player?.play() }
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if (view.player?.currentItem?.asset as? AVURLAsset)?.url != url {
            view.player?.pause()
            view.player = AVPlayer(url: url)
            if !AppState.isTesting { view.player?.play() }
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) {
        view.player?.pause()
        view.player = nil
    }
}
