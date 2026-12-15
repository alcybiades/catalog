import AppKit
import PDFKit
import Quartz

/// A Word or Pages document's tab (and the assistant lightbox's), read-only.
/// Quick Look's system generators render it in process (`QLPreviewView`):
/// Office's for Word files, iWork's for Pages. The file's structure is
/// checked off the main thread first, so a damaged file shows an error
/// rather than Quick Look's generic icon; a Pages file macOS can't render
/// shows its embedded preview, and a Word file Quick Look can't take (or a
/// `.doc` that is really RTF) shows its text on a page. A glass button
/// opens it in Word or Pages (see `DocumentApps`). The file is watched and
/// shown again when it changes; Quick Look lets go of it when the tab does.
final class DocumentPane: NSView, ThemeRefreshing {
    enum Chrome { case tab, lightbox }
    enum State: Equatable { case idle, loading, ready, failed }

    /// Test mode: `--document-fallback` shows the fallbacks (a Word file's
    /// text, a Pages file's embedded preview) instead of Quick Look.
    static var forcesFallback = AppState.isTesting && CommandLine.arguments.contains("--document-fallback")

    let chrome: Chrome
    private(set) var url: URL?
    private(set) var state: State = .idle
    private(set) var rendering: DocumentFile.Rendering?
    /// The document's words once read (Word files, and Pages files with
    /// an embedded PDF): the status line's count and the assistant's text.
    private(set) var text: String?
    /// Called when the document loads, fails, or its text arrives.
    var onChange: (() -> Void)?

    private(set) var quickLook: QLPreviewView?
    private let pdfView = CatalogPDFView()
    private let imageView = NSImageView()
    private let paper = DocumentPaperView()
    private let icon = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let spinner = NSProgressIndicator()
    private let errorButton = NSButton(title: "", target: nil, action: nil)
    private let messageStack: NSStackView
    private let openGlass = NSGlassEffectView()
    private let openButton = NSButton(title: "", target: nil, action: nil)
    private let moreButton = NSButton()
    private lazy var openButtonWidth = openButton.widthAnchor.constraint(equalToConstant: 100)
    private var choices: [DocumentApp] = []
    private var watcher: FileWatcher?
    private var generation = 0
    private var spinnerDelay: DispatchWorkItem?

    init(chrome: Chrome = .tab) {
        self.chrome = chrome
        messageStack = NSStackView(views: [icon, spinner, message, errorButton])
        super.init(frame: .zero)
        wantsLayer = true

        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.pageBreakMargins = PDFPane.pageMargins
        pdfView.pageShadowsEnabled = true
        pdfView.autoScales = true
        pdfView.fileURL = { [weak self] in self?.url }
        pdfView.isHidden = true
        imageView.imageScaling = .scaleProportionallyDown
        imageView.wantsLayer = true
        imageView.shadow = Self.pageShadow
        imageView.isHidden = true
        paper.isHidden = true

        icon.symbolConfiguration = .init(pointSize: 30, weight: .light)
        message.alignment = .center
        message.maximumNumberOfLines = 4
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        errorButton.bezelStyle = .push
        errorButton.target = self; errorButton.action = #selector(openPrimary)
        messageStack.orientation = .vertical
        messageStack.alignment = .centerX
        messageStack.spacing = 12
        messageStack.setCustomSpacing(16, after: message)
        messageStack.isHidden = true

        // The open button matches the video player's Open in Editor: a
        // glass capsule, top right, with the other apps in a menu beside it.
        openButton.isBordered = false
        openButton.imagePosition = .imageLeading
        openButton.imageHugsTitle = true
        openButton.target = self; openButton.action = #selector(openPrimary)
        openButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        openButton.setContentHuggingPriority(.required, for: .horizontal)
        moreButton.isBordered = false
        moreButton.image = NSImage(systemSymbolName: "chevron.down", accessibilityDescription: "More Ways to Open")
        moreButton.symbolConfiguration = .init(pointSize: 9.5, weight: .bold)
        moreButton.toolTip = "More Ways to Open"
        moreButton.target = self; moreButton.action = #selector(showMore)
        moreButton.widthAnchor.constraint(equalToConstant: 18).isActive = true
        let divider = NSBox()
        divider.boxType = .separator
        divider.heightAnchor.constraint(equalToConstant: 14).isActive = true
        let row = NSStackView(views: [openButton, divider, moreButton])
        row.spacing = 7
        row.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 9)
        openGlass.contentView = row
        openGlass.cornerRadius = 16
        openGlass.isHidden = true

        [pdfView, imageView, paper, messageStack, openGlass].forEach(addSubview)
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    private static var pageShadow: NSShadow {
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        shadow.shadowBlurRadius = 8
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        return shadow
    }

    func applyTheme() {
        let dark = chrome == .lightbox || Theme.palette.isDark
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        pdfView.backgroundColor = .clear
        message.font = Theme.interfaceFont(size: 14)
        message.textColor = chrome == .lightbox ? .white : Theme.secondary
        icon.contentTintColor = chrome == .lightbox ? .white : Theme.secondary
        moreButton.contentTintColor = Theme.foreground
        updateOpenButton()
        quickLook?.appearance = appearance
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Layout

    /// Where the document goes: below the open button (as the video
    /// player leaves room for Open in Editor); the page actions and status
    /// line float over its foot.
    private var contentArea: NSRect {
        guard chrome == .tab else { return bounds }
        let top: CGFloat = openGlass.isHidden ? 0 : 52
        return NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - top))
    }

    /// Quick Look draws a Pages document as its pages' picture across the
    /// whole view, so it gets a page-wide column; a Word document's preview
    /// sets its own page width.
    private var quickLookFrame: NSRect {
        let area = contentArea
        guard let url, DocumentFormat(url: url) == .pages else { return area }
        let width = min(area.width - (chrome == .tab ? 48 : 0), 720)
        return NSRect(x: ((area.width - width) / 2).rounded(), y: area.minY, width: width, height: area.height)
    }

    override func layout() {
        super.layout()
        let area = contentArea
        quickLook?.frame = quickLookFrame
        pdfView.frame = area
        paper.frame = area
        if let image = imageView.image, image.size.width > 0, image.size.height > 0 {
            let box = area.insetBy(dx: 32, dy: 24).insetBy(dx: 0, dy: chrome == .tab ? 18 : 0)
            let scale = min(1, box.width / image.size.width, box.height / image.size.height)
            let size = NSSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
            imageView.frame = NSRect(x: (box.midX - size.width / 2).rounded(), y: (box.midY - size.height / 2).rounded(),
                                     width: size.width, height: size.height)
        }
        openGlass.contentView?.layoutSubtreeIfNeeded()
        let glass = openGlass.contentView?.fittingSize ?? openGlass.fittingSize
        openGlass.frame = NSRect(x: bounds.maxX - glass.width - 16, y: bounds.maxY - glass.height - 12,
                                 width: glass.width, height: glass.height)
        let fitting = messageStack.fittingSize
        let width = min(max(fitting.width, 320), bounds.width - 40)
        messageStack.frame = NSRect(x: ((bounds.width - width) / 2).rounded(), y: ((bounds.height - fitting.height) / 2).rounded(),
                                    width: width, height: fitting.height)
    }

    // MARK: Loading

    /// Shows the document at `url`: its structure is checked off the main
    /// thread, then Quick Look (or a fallback) renders it.
    func show(_ url: URL) {
        suspend()
        self.url = url
        state = .loading
        choices = DocumentApps.choices(for: url)
        updateOpenButton()
        openGlass.isHidden = chrome != .tab
        version = DocumentFile.Version(url)
        load(url, token: generation)
        watcher = FileWatcher(url: url) { [weak self] in self?.reload() }
    }

    /// Lets go of the document (Quick Look closes its preview, and with it the file).
    func suspend() {
        generation += 1
        spinnerDelay?.cancel(); spinnerDelay = nil
        watcher = nil
        closeQuickLook()
        pdfView.document = nil
        pdfView.isHidden = true
        imageView.image = nil
        imageView.isHidden = true
        paper.clear()
        paper.isHidden = true
        messageStack.isHidden = true
        openGlass.isHidden = true
        spinner.stopAnimation(nil)
        url = nil
        version = nil
        rendering = nil
        text = nil
        state = .idle
    }

    private func closeQuickLook() {
        guard let quickLook else { return }
        quickLook.close()
        quickLook.removeFromSuperview()
        self.quickLook = nil
    }

    /// The file as last shown: Quick Look's reading touches its attributes
    /// (which the watcher reports), so only a new version reloads.
    private var version: DocumentFile.Version?

    /// The file changed on disk (saved from Pages or Word alongside): show it again.
    private func reload() {
        guard let url else { return }
        let current = DocumentFile.Version(url)
        guard current != version else { return }
        version = current
        generation += 1
        load(url, token: generation, replacing: true)
    }

    private func load(_ url: URL, token: Int, replacing: Bool = false) {
        let started = Date()
        if !replacing {
            // A spinner only when the check is slow enough to notice.
            let delay = DispatchWorkItem { [weak self] in
                guard let self, self.generation == token, self.state == .loading else { return }
                self.showProgress("Opening “\(url.lastPathComponent)”…")
            }
            spinnerDelay = delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2, execute: delay)
        }
        let quickLook = !Self.forcesFallback
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = DocumentFile.rendering(for: url, quickLook: quickLook)
            // The fallback page's text is read here too, off the main thread.
            let attributed: NSAttributedString? = if case .success(.text) = result { DocumentFile.attributedText(url) } else { nil }
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.spinnerDelay?.cancel()
                switch result {
                case .success(let rendering):
                    self.present(rendering, attributed: attributed, url: url)
                case .failure(let problem):
                    self.fail(problem, url: url)
                }
                AgentMediaLoader.log("document \(url.lastPathComponent) \(self.renderingName) in \(Int(Date().timeIntervalSince(started) * 1000))ms")
            }
        }
    }

    var renderingName: String {
        switch rendering {
        case .quickLook?: "quick-look"
        case .text?: "text"
        case .embeddedPDF?: "embedded-pdf"
        case .embeddedImage?: "embedded-image"
        case nil: state == .failed ? "failed" : "none"
        }
    }

    private func present(_ rendering: DocumentFile.Rendering, attributed: NSAttributedString?, url: URL) {
        self.rendering = rendering
        spinner.stopAnimation(nil)
        messageStack.isHidden = true
        let previous = quickLook
        quickLook = nil
        pdfView.isHidden = true
        imageView.isHidden = true
        paper.isHidden = true
        switch rendering {
        case .quickLook:
            guard let view = QLPreviewView(frame: quickLookFrame, style: .normal) else {
                // No Quick Look view: a Word file's text, a Pages file's preview.
                previous?.close(); previous?.removeFromSuperview()
                if let fallback = DocumentFile.rendering(for: url, quickLook: false).value {
                    present(fallback, attributed: fallback == .text ? DocumentFile.attributedText(url) : nil, url: url)
                } else {
                    fail(.damaged(DocumentFormat(url: url) ?? .word), url: url)
                }
                return
            }
            view.shouldCloseWithWindow = false
            view.autostarts = true
            view.appearance = appearance
            view.previewItem = url as NSURL
            if DocumentFormat(url: url) == .pages {
                // The column's edge, so the page reads as one on a light backdrop.
                view.wantsLayer = true
                view.shadow = Self.pageShadow
            }
            addSubview(view, positioned: .below, relativeTo: messageStack)
            quickLook = view
            // A reload swaps the new preview in over the old one once it
            // has had a moment to draw, rather than flashing empty.
            if let previous {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { previous.close(); previous.removeFromSuperview() }
            }
        case .text:
            previous?.close(); previous?.removeFromSuperview()
            paper.show(attributed ?? NSAttributedString())
            paper.isHidden = false
        case .embeddedPDF(let data):
            previous?.close(); previous?.removeFromSuperview()
            pdfView.document = PDFDocument(data: data)
            pdfView.displaysPageBreaks = true
            pdfView.pageBreakMargins = PDFPane.pageMargins
            pdfView.autoScales = true
            pdfView.fixInsets()
            pdfView.isHidden = false
            // The very top, margin included (as the PDF viewer opens).
            pdfView.frame = contentArea
            pdfView.layoutDocumentView()
            if let documentView = pdfView.documentView {
                documentView.scroll(NSPoint(x: 0, y: documentView.isFlipped ? 0 : documentView.bounds.maxY))
            }
        case .embeddedImage(let data):
            previous?.close(); previous?.removeFromSuperview()
            imageView.image = NSImage(data: data)
            imageView.isHidden = false
        }
        state = .ready
        openGlass.isHidden = chrome != .tab
        needsLayout = true
        onChange?()
        if case .text = rendering, let attributed {
            text = attributed.string
            onChange?()
        } else {
            readText(url)
        }
    }

    /// The words, for the status line and the assistant, off the main thread.
    private func readText(_ url: URL) {
        let token = generation
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let text = DocumentFile.plainText(url)
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.text = text
                self.onChange?()
            }
        }
    }

    private func fail(_ problem: DocumentFile.Problem, url: URL) {
        closeQuickLook()
        rendering = nil
        state = .failed
        pdfView.isHidden = true
        imageView.isHidden = true
        paper.isHidden = true
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        icon.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        icon.isHidden = false
        message.stringValue = "“\(url.lastPathComponent)” can’t be shown. \(problem.message)"
        // The open button moves to the middle, with the message.
        openGlass.isHidden = true
        let primary = choices.first
        errorButton.title = primary?.title ?? "Reveal in Finder"
        errorButton.isHidden = problem == .missing || chrome != .tab
        messageStack.isHidden = false
        needsLayout = true
        onChange?()
    }

    private func showProgress(_ text: String) {
        icon.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        message.stringValue = text
        errorButton.isHidden = true
        messageStack.isHidden = false
        needsLayout = true
    }

    // MARK: Opening elsewhere

    private func updateOpenButton() {
        guard let primary = choices.first else { return }
        let title = NSAttributedString(string: primary.title, attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: Theme.foreground,
        ])
        openButton.attributedTitle = title
        openButton.image = DocumentApps.icon(for: primary)
        // A borderless button's own measure clips its title beside an icon.
        openButtonWidth.constant = ceil(title.size().width) + (openButton.image.map { ceil($0.size.width) + 6 } ?? 0) + 6
        openButtonWidth.isActive = true
        openButton.contentTintColor = Theme.foreground
        openButton.toolTip = primary.url.map { "Open “\(url?.lastPathComponent ?? "")” in \($0.deletingPathExtension().lastPathComponent)" }
        let more = choices.count > 1
        moreButton.isHidden = !more
        (openGlass.contentView as? NSStackView)?.views.forEach { if $0 is NSBox { $0.isHidden = !more } }
        (openGlass.contentView as? NSStackView)?.edgeInsets.right = more ? 9 : 13
        needsLayout = true
    }

    @objc private func openPrimary() {
        guard let choice = choices.first else { return }
        open(choice)
    }

    @objc private func showMore() {
        let menu = NSMenu()
        for choice in choices.dropFirst() {
            let item = NSMenuItem(title: choice.title, action: #selector(openChoice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.title
            item.image = DocumentApps.icon(for: choice)
            if choice.kind == .finder, menu.items.count > 0 { menu.addItem(.separator()) }
            menu.addItem(item)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: moreButton.bounds.maxY + 6), in: moreButton)
    }

    @objc private func openChoice(_ sender: NSMenuItem) {
        guard let title = sender.representedObject as? String, let choice = choices.first(where: { $0.title == title }) else { return }
        open(choice)
    }

    private func open(_ choice: DocumentApp) {
        guard let url else { return }
        DocumentApps.open(url, with: choice)
    }

    /// The document's actions (the open choices, then the media actions).
    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url else { return nil }
        let menu = NSMenu()
        for choice in choices where choice.kind != .finder {
            let item = NSMenuItem(title: choice.title, action: #selector(openChoice(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = choice.title
            menu.addItem(item)
        }
        if !menu.items.isEmpty { menu.addItem(.separator()) }
        ImageClipboard.menuItems(for: url).forEach(menu.addItem)
        return menu.items.isEmpty ? nil : menu
    }

    // MARK: Keys

    private var isFocused: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    /// Quick Look's view hosts the generator's content (a web view, out of
    /// process) and would take ⌘-keys meant for the window — ⌘W, ⌘F, the
    /// tab keys — once clicked: the main menu answers them first.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let quickLook, isFocused, let responder = window?.firstResponder as? NSView, responder.isDescendant(of: quickLook),
           event.modifierFlags.contains(.command), NSApp.mainMenu?.performKeyEquivalent(with: event) == true {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    /// Where focus goes when the tab is shown: the text or PDF when there's
    /// one to scroll with the keyboard, else the pane (not Quick Look's view).
    var focusView: NSView {
        switch rendering {
        case .text?: paper.textView
        case .embeddedPDF?: pdfView
        default: self
        }
    }

    // MARK: Status

    /// The status line: name, kind, words (when known) and file size.
    func status(name: String) -> String {
        var parts = [name]
        if let url, let format = DocumentFormat(url: url) { parts.append(format.displayName) }
        if let text { parts.append("\(DocumentFile.wordCount(text).formatted())w") }
        if let url, let size = Self.byteSize(url) {
            parts.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    /// A file's size, or a package's (its files').
    private static func byteSize(_ url: URL) -> Int64? {
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
        guard values?.isDirectory == true else { return values?.fileSize.map(Int64.init) }
        let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey])
        var total: Int64 = 0
        while let file = enumerator?.nextObject() as? URL {
            total += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }
}

/// A Word file read as text (Quick Look's fallback), laid out on a white
/// page centered on the theme's backdrop, scrolling, selectable and
/// searchable with the find bar.
final class DocumentPaperView: NSView {
    let textView = NSTextView()
    private let scroll = NSScrollView()
    private let canvas = FlippedView()
    private static let inset = NSSize(width: 56, height: 52)

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.automaticallyAdjustsContentInsets = false
        scroll.documentView = canvas
        textView.isEditable = false
        textView.isSelectable = true
        textView.drawsBackground = true
        textView.backgroundColor = .white
        // The document's own colors, on paper, in every theme.
        textView.appearance = NSAppearance(named: .aqua)
        textView.textContainerInset = Self.inset
        textView.isVerticallyResizable = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.wantsLayer = true
        textView.shadow = {
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            shadow.shadowBlurRadius = 8
            shadow.shadowOffset = NSSize(width: 0, height: -2)
            return shadow
        }()
        canvas.addSubview(textView)
        addSubview(scroll)
    }
    required init?(coder: NSCoder) { fatalError() }

    func show(_ text: NSAttributedString) {
        textView.textStorage?.setAttributedString(text)
        needsLayout = true
    }

    func clear() { textView.textStorage?.setAttributedString(NSAttributedString()) }

    override func layout() {
        super.layout()
        scroll.frame = bounds
        // A US Letter page's width, narrower in a narrow window.
        let width = min(612, max(240, bounds.width - 48))
        guard let container = textView.textContainer, let layout = textView.layoutManager else { return }
        container.containerSize = NSSize(width: width - 2 * Self.inset.width, height: .greatestFiniteMagnitude)
        container.widthTracksTextView = false
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container).height + 2 * Self.inset.height
        let height = max(used, width * 11 / 8.5)
        let canvasWidth = scroll.contentSize.width
        textView.frame = NSRect(x: ((canvasWidth - width) / 2).rounded(), y: 24, width: width, height: height.rounded())
        canvas.frame = NSRect(x: 0, y: 0, width: canvasWidth, height: max(scroll.contentSize.height, height + 24 + 72))
    }
}

private final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

private extension Result {
    var value: Success? { try? get() }
}

extension DocumentApps {
    /// The button's picture: the app's icon, else a symbol.
    static func icon(for choice: DocumentApp) -> NSImage? {
        let size = NSSize(width: 16, height: 16)
        switch choice.kind {
        case .app, .defaultApp:
            guard let app = choice.url, FileManager.default.fileExists(atPath: app.path) else {
                return NSImage(systemSymbolName: "arrow.up.forward.app", accessibilityDescription: nil)
            }
            let image = NSWorkspace.shared.icon(forFile: app.path)
            image.size = size
            return image
        case .finder:
            return NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        }
    }

    /// Test mode: `--document-apps word,pages,default` (or `none`) says
    /// which apps are installed, and opening only logs (with
    /// `CATALOG_MEDIA_LOG=path`) instead of launching anything.
    static func configureForTesting() {
        guard AppState.isTesting, let index = CommandLine.arguments.firstIndex(of: "--document-apps"),
              CommandLine.arguments.indices.contains(index + 1) else { return }
        let installed = Set(CommandLine.arguments[index + 1].lowercased().split(separator: ",").map(String.init))
        let apps = [pagesID: ("pages", "/Applications/Pages.app"), wordID: ("word", "/Applications/Microsoft Word.app"),
                    numbersID: ("numbers", "/Applications/Numbers.app"), excelID: ("excel", "/Applications/Microsoft Excel.app")]
        locate = { id in
            guard let app = apps[id], installed.contains(app.0) else { return nil }
            return URL(fileURLWithPath: app.1)
        }
        defaultApp = { _ in installed.contains("default") ? URL(fileURLWithPath: "/System/Applications/TextEdit.app") : nil }
    }

    /// Opens `url` with the choice (in test mode, logs instead).
    static func open(_ url: URL, with choice: DocumentApp) {
        if AppState.isTesting {
            AgentMediaLoader.log("document open \(choice.title) \(url.lastPathComponent)")
            return
        }
        switch choice.kind {
        case .app:
            guard let app = choice.url else { return }
            NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration())
        case .defaultApp:
            NSWorkspace.shared.open(url)
        case .finder:
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }
}
