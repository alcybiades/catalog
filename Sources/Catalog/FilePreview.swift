import AppKit

/// A tab's non-text file: an image, shown whole, a PDF in PDFKit's view,
/// a video in the media player, an audio file in the audio viewer
/// (waveform, tags, transport), a 3D model in the model viewer, a Word or
/// Pages document through Quick Look, a spreadsheet in its grid, or a note
/// that the file cannot be rendered.
final class FilePreview: NSView, ThemeRefreshing {
    private let imageView = NSImageView()
    private let message = NSTextField(labelWithString: "")
    let pdf = PDFPane()
    let video = VideoPane()
    let audio = AudioPane()
    let model = ModelPane()
    let document = DocumentPane()
    let spreadsheet = SpreadsheetPane()
    private var shownURL: URL?
    private var originalRequest: ImageRequest?
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.wantsLayer = true
        message.font = Theme.interfaceFont(size: 14); message.alignment = .center
        pdf.isHidden = true
        video.isHidden = true
        audio.isHidden = true
        model.isHidden = true
        document.isHidden = true
        spreadsheet.isHidden = true
        applyTheme()
        [imageView, message, pdf, video, audio, model, document, spreadsheet].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }
    func applyTheme() { message.textColor = Theme.secondary }
    override var acceptsFirstResponder: Bool { true }
    override func layout() {
        super.layout()
        imageView.frame = imageFrame
        pdf.frame = bounds
        if !video.isInFullScreenMode { video.frame = bounds }
        audio.frame = bounds
        model.frame = bounds
        document.frame = bounds
        spreadsheet.frame = bounds
        message.frame = NSRect(x: 20, y: bounds.midY - 30, width: max(0, bounds.width - 40), height: 60)
    }
    private var imageFrame: NSRect {
        NSRect(x: 24, y: 24, width: max(0, bounds.width - 48), height: max(0, bounds.height - 48))
    }
    /// The image is drawn whole rather than selectable, so its actions live
    /// on a right-click (Copy as Embedded Quote is also ⇧⌘C).
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url = shownURL, !imageView.isHidden else { return nil }
        let items = ImageClipboard.menuItems(for: url)
        guard !items.isEmpty else { return nil }
        let menu = NSMenu()
        items.forEach(menu.addItem)
        return menu
    }

    func suspend() {
        originalRequest?.cancel(); originalRequest = nil
        imageView.image = nil
        pdf.suspend()
        pdf.isHidden = true
        video.suspend()
        video.isHidden = true
        audio.suspend()
        audio.isHidden = true
        model.suspend()
        model.isHidden = true
        document.suspend()
        document.isHidden = true
        spreadsheet.suspend()
        spreadsheet.isHidden = true
        shownURL = nil
    }
    /// Shows `doc`; an image grows from `origin` (window coordinates), the
    /// icon it was opened from.
    func show(_ doc: Document, from origin: NSRect? = nil) {
        // Chrome refreshes re-show the current file constantly.
        guard doc.url == nil || doc.url != shownURL else { return }
        suspend()
        shownURL = doc.url
        imageView.isHidden = doc.kind != .image
        if doc.kind == .pdf, let url = doc.url {
            message.isHidden = true
            pdf.isHidden = false
            pdf.show(url)
            return
        }
        if doc.kind == .audio, let url = doc.url {
            message.isHidden = true
            audio.isHidden = false
            audio.show(url)
            return
        }
        if doc.kind.isPlayable, let url = doc.url {
            message.isHidden = true
            video.isHidden = false
            video.show(url)
            return
        }
        if doc.kind == .model, let url = doc.url {
            message.isHidden = true
            model.isHidden = false
            model.show(url)
            return
        }
        if doc.kind == .document, let url = doc.url {
            message.isHidden = true
            document.isHidden = false
            document.show(url)
            return
        }
        if doc.kind == .spreadsheet, let url = doc.url {
            message.isHidden = true
            spreadsheet.isHidden = false
            spreadsheet.show(url)
            return
        }
        guard let url = doc.url, doc.kind == .image else {
            message.stringValue = "Rendering not yet supported"
            message.isHidden = false
            return
        }
        message.stringValue = "Loading image…"; message.isHidden = false
        originalRequest = ImageLoader.shared.original(url) { [weak self] image in
            guard let self else { return }
            self.originalRequest = nil
            self.imageView.image = image
            self.message.stringValue = "This image could not be loaded"
            self.message.isHidden = image != nil
            if let origin, image != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
                self.imageView.frame = self.convert(origin, from: nil)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.24
                    context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                    self.imageView.animator().frame = self.imageFrame
                }
            }
        }
    }
}
