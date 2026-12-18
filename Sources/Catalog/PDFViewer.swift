import AppKit
import PDFKit

/// A PDF tab's page: PDFKit's view, scrolling continuously and fit to the
/// width, over the theme's backdrop. It loads off the main thread, asks for
/// a password when the file is locked, says so when it can't be read, and
/// reloads (keeping its page) when the file changes on disk.
final class PDFPane: NSView, ThemeRefreshing, NSSearchFieldDelegate, PDFDocumentDelegate {
    let pdfView = CatalogPDFView()
    private let message = NSTextField(labelWithString: "")
    private let lockIcon = NSImageView()
    private let password = NSSecureTextField()
    private let unlock = NSButton(title: "Unlock", target: nil, action: nil)
    private let lockStack: NSStackView
    private let findBar = NSGlassEffectView()
    private let findField = NSSearchField()
    private let findCount = NSTextField(labelWithString: "")
    private var watcher: FileWatcher?
    private var generation = 0
    private var matches: [PDFSelection] = []
    private var matchIndex = -1
    /// Where each PDF was left, so switching tabs (or windows) and back
    /// returns to the same page.
    private static var positions: [String: Int] = [:]
    static let pageMargins = NSEdgeInsets(top: 14, left: 24, bottom: 14, right: 24)

    private(set) var url: URL?
    /// The page on screen (1-based) and the page count, once loaded.
    private(set) var page: (number: Int, count: Int)?
    /// Called when the page, the document or its outline changes.
    var onChange: (() -> Void)?

    override init(frame: NSRect) {
        lockStack = NSStackView(views: [lockIcon, message, password, unlock])
        super.init(frame: frame)
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.displaysPageBreaks = true
        pdfView.pageBreakMargins = Self.pageMargins
        pdfView.pageShadowsEnabled = true
        pdfView.autoScales = true
        pdfView.maxScaleFactor = 8
        pdfView.minScaleFactor = 0.1
        pdfView.onFind = { [weak self] in self?.showFind() }
        pdfView.fileURL = { [weak self] in self?.url }
        message.alignment = .center
        message.maximumNumberOfLines = 3
        message.lineBreakMode = .byWordWrapping
        lockIcon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
        lockIcon.symbolConfiguration = .init(pointSize: 30, weight: .light)
        password.placeholderString = "Password"
        password.target = self; password.action = #selector(tryUnlock)
        password.widthAnchor.constraint(equalToConstant: 220).isActive = true
        unlock.target = self; unlock.action = #selector(tryUnlock)
        unlock.bezelStyle = .push
        unlock.keyEquivalent = "\r"
        lockStack.orientation = .vertical
        lockStack.alignment = .centerX
        lockStack.spacing = 12
        lockStack.setCustomSpacing(16, after: lockIcon)

        findField.placeholderString = "Find in PDF"
        findField.delegate = self
        findField.sendsSearchStringImmediately = false
        findField.sendsWholeSearchString = false
        findField.target = self; findField.action = #selector(findChanged)
        findField.controlSize = .regular
        findCount.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let previous = Self.findButton("chevron.up", "Previous Match (⇧↩)", #selector(findPrevious), target: self)
        let next = Self.findButton("chevron.down", "Next Match (↩)", #selector(findNext), target: self)
        let done = Self.findButton("xmark", "Done (Esc)", #selector(hideFind), target: self)
        let row = NSStackView(views: [findField, findCount, previous, next, done])
        row.spacing = 6
        row.edgeInsets = NSEdgeInsets(top: 6, left: 8, bottom: 6, right: 6)
        findField.widthAnchor.constraint(equalToConstant: 200).isActive = true
        findBar.contentView = row
        findBar.cornerRadius = 18
        findBar.isHidden = true

        [pdfView, lockStack, findBar].forEach(addSubview)
        applyTheme()
        NotificationCenter.default.addObserver(self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: pdfView)
        NotificationCenter.default.addObserver(self, selector: #selector(findEnded(_:)), name: .PDFDocumentDidEndFind, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    private static func findButton(_ symbol: String, _ label: String, _ action: Selector, target: AnyObject) -> NSButton {
        let button = NSButton(image: NSImage(systemSymbolName: symbol, accessibilityDescription: label)!, target: target, action: action)
        button.isBordered = false
        button.toolTip = label
        button.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        button.widthAnchor.constraint(equalToConstant: 22).isActive = true
        return button
    }

    func applyTheme() {
        // Clear, so the pages sit on the window's own themed backdrop, as
        // an image does.
        pdfView.clearBackdrop()
        message.font = Theme.interfaceFont(size: 14)
        message.textColor = Theme.secondary
        lockIcon.contentTintColor = Theme.secondary
        findCount.textColor = Theme.secondary
        appearance = NSAppearance(named: Theme.palette.isDark ? .darkAqua : .aqua)
    }

    override func layout() {
        super.layout()
        pdfView.frame = bounds
        let fitting = lockStack.fittingSize
        let width = min(max(fitting.width, 300), bounds.width - 40)
        lockStack.frame = NSRect(x: ((bounds.width - width) / 2).rounded(), y: ((bounds.height - fitting.height) / 2).rounded(),
                                 width: width, height: fitting.height)
        let size = findBar.fittingSize
        findBar.frame = NSRect(x: bounds.maxX - size.width - 16, y: bounds.maxY - size.height - 12, width: size.width, height: size.height)
    }

    // MARK: Loading

    /// Shows the PDF at `url`, read off the main thread.
    func show(_ url: URL) {
        suspend()
        self.url = url
        presentations = 0
        showMessage("Loading PDF…")
        load(url)
        watcher = FileWatcher(url: url) { [weak self] in self?.reload() }
    }

    /// Lets go of the document, remembering its page.
    func suspend() {
        rememberPosition()
        generation += 1
        watcher = nil
        version = nil
        hideFind()
        pdfView.document?.cancelFindString()
        pdfView.document = nil
        url = nil
        page = nil
    }

    private func rememberPosition() {
        if let url, let document = pdfView.document, let current = pageOnScreen {
            Self.positions[url.standardizedFileURL.path] = document.index(for: current)
        }
    }

    /// The file as last read (inode, modification date, size).
    private var version: DocumentFile.Version?
    /// How many times a document has been put on screen since `show`
    /// (the first load included): tests check a file is read only once.
    private(set) var presentations = 0

    /// The file changed on disk: read it again, staying on the same page.
    /// Only a real change counts: opening a PDF maps it, and mapping a file
    /// touches its access time, which the watcher sees as an attribute
    /// change. Reloading on that would map it again and loop for good, the
    /// pages replaced every few frames before they finish drawing.
    private func reload() {
        guard let url else { return }
        let current = DocumentFile.Version(url)
        guard current != version else { return }
        AgentMediaLoader.log("pdf reload \(url.lastPathComponent)")
        rememberPosition()
        load(url)
    }

    private func load(_ url: URL) {
        version = DocumentFile.Version(url)
        generation += 1
        let token = generation
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let started = Date()
            let document = PDFDocument(url: url)
            let read = Date().timeIntervalSince(started)
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                let shown = Date()
                self.present(document, url: url, page: Self.positions[url.standardizedFileURL.path])
                AgentMediaLoader.log("pdf load \(url.lastPathComponent) \(document?.pageCount ?? 0) pages, read in \(Int(read * 1000))ms, "
                                     + "shown in \(Int(Date().timeIntervalSince(shown) * 1000))ms on the main thread")
            }
        }
    }

    private func present(_ document: PDFDocument?, url: URL, page index: Int?) {
        presentations += 1
        guard let document else {
            pdfView.document = nil
            page = nil
            showMessage("“\(url.lastPathComponent)” can’t be opened. It may be damaged or not a PDF.")
            onChange?()
            return
        }
        if document.isLocked {
            pdfView.document = nil
            page = nil
            pendingLocked = document
            showLock(for: url)
            onChange?()
            return
        }
        guard document.pageCount > 0 else {
            pdfView.document = nil
            page = nil
            showMessage("“\(url.lastPathComponent)” has no pages.")
            onChange?()
            return
        }
        lockStack.isHidden = true
        pdfView.isHidden = false
        document.delegate = self
        pdfView.document = document
        // Room around the pages, like the image viewer's, so the theme's
        // backdrop frames them (set again: a new document resets layout).
        pdfView.displaysPageBreaks = true
        pdfView.pageBreakMargins = PDFPane.pageMargins
        pdfView.autoScales = true
        pdfView.fixInsets()
        if let index, index > 0, index < document.pageCount, let target = document.page(at: index) {
            pdfView.go(to: target)
        } else {
            // The very top, margin included, not wherever PDFKit's first
            // layout left it.
            pdfView.layoutDocumentView()
            if let documentView = pdfView.documentView {
                documentView.scroll(NSPoint(x: 0, y: documentView.isFlipped ? 0 : documentView.bounds.maxY))
            }
        }
        updatePage()
    }

    private var pendingLocked: PDFDocument?

    private func showMessage(_ text: String) {
        pdfView.isHidden = true
        message.stringValue = text
        [lockIcon, password, unlock].forEach { $0.isHidden = true }
        lockStack.isHidden = false
        needsLayout = true
    }

    private func showLock(for url: URL) {
        pdfView.isHidden = true
        message.stringValue = "“\(url.lastPathComponent)” is protected by a password."
        [lockIcon, password, unlock].forEach { $0.isHidden = false }
        password.stringValue = ""
        lockStack.isHidden = false
        needsLayout = true
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.password.isHidden else { return }
            self.window?.makeFirstResponder(self.password)
        }
    }

    @objc private func tryUnlock() {
        guard let document = pendingLocked, let url else { return }
        if document.unlock(withPassword: password.stringValue) {
            pendingLocked = nil
            present(document, url: url, page: nil)
            window?.makeFirstResponder(pdfView)
        } else {
            message.stringValue = "That password didn’t unlock “\(url.lastPathComponent)”. Try again."
            password.selectText(nil)
            NSSound.beep()
        }
    }

    @objc private func pageChanged() { updatePage() }

    /// The page at the top of the view (where `go(to:)` puts a page). PDFKit's
    /// `currentPage` only follows its own scrolling, not a scripted one.
    private var pageOnScreen: PDFPage? {
        let inset = PDFPane.pageMargins.top + 6
        let top = NSPoint(x: pdfView.bounds.midX, y: pdfView.isFlipped ? inset : pdfView.bounds.maxY - inset)
        return pdfView.page(for: top, nearest: true) ?? pdfView.currentPage
    }

    private func updatePage() {
        guard let document = pdfView.document, let current = pageOnScreen else { return }
        let next = (document.index(for: current) + 1, document.pageCount)
        if page?.number != next.0 || page?.count != next.1 {
            page = next
            onChange?()
        }
    }

    /// How far down the pages are scrolled, in points from the top of the
    /// document view (scripting's `--scroll` and tests).
    var scrollOffset: CGFloat {
        get {
            guard let documentView = pdfView.documentView, let clip = documentView.enclosingScrollView?.contentView else { return 0 }
            let visible = documentView.convert(clip.bounds, from: clip)
            return documentView.isFlipped ? visible.minY : documentView.bounds.maxY - visible.maxY
        }
        set {
            guard let documentView = pdfView.documentView, let clip = documentView.enclosingScrollView?.contentView else { return }
            let visible = documentView.convert(clip.bounds, from: clip)
            documentView.scroll(NSPoint(x: visible.minX, y: documentView.isFlipped ? newValue : documentView.bounds.maxY - newValue - visible.height))
            updatePage()
        }
    }

    // MARK: Outline

    /// The document's bookmarks, flattened (three levels deep) for the
    /// bar's Contents menu; ids are their order.
    var outline: [(id: String, title: String, level: Int)] {
        guard let root = pdfView.document?.outlineRoot else { return [] }
        var entries: [(String, String, Int)] = []
        func walk(_ item: PDFOutline, level: Int) {
            for index in 0..<item.numberOfChildren {
                guard let child = item.child(at: index), entries.count < 500 else { continue }
                let title = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !title.isEmpty { entries.append((String(entries.count), title, level)) }
                if level < 3 { walk(child, level: level + 1) }
            }
        }
        walk(root, level: 1)
        return entries
    }

    /// Goes to an outline entry (nil: the first page).
    func go(toOutline id: String?) {
        guard let document = pdfView.document else { return }
        guard let id, let wanted = Int(id), let root = document.outlineRoot else {
            if let first = document.page(at: 0) { pdfView.go(to: first) }
            return
        }
        var count = 0
        func find(_ item: PDFOutline, level: Int) -> PDFOutline? {
            for index in 0..<item.numberOfChildren {
                guard let child = item.child(at: index) else { continue }
                if !(child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if count == wanted { return child }
                    count += 1
                }
                if level < 3, let found = find(child, level: level + 1) { return found }
            }
            return nil
        }
        guard let item = find(root, level: 1) else { return }
        if let destination = item.destination { pdfView.go(to: destination) }
        else if let action = item.action { pdfView.perform(action) }
    }

    // MARK: Find

    func showFind() {
        guard pdfView.document != nil else { NSSound.beep(); return }
        findBar.isHidden = false
        needsLayout = true
        window?.makeFirstResponder(findField)
        findField.selectText(nil)
    }

    @objc func hideFind() {
        guard !findBar.isHidden else { return }
        findBar.isHidden = true
        pdfView.document?.cancelFindString()
        pdfView.highlightedSelections = nil
        matches = []
        matchIndex = -1
        findCount.stringValue = ""
        if window?.firstResponder === findField.currentEditor() { window?.makeFirstResponder(pdfView) }
    }

    @objc private func findChanged() {
        guard let document = pdfView.document else { return }
        document.cancelFindString()
        matches = []
        matchIndex = -1
        pdfView.highlightedSelections = nil
        let query = findField.stringValue
        findCount.stringValue = ""
        guard !query.isEmpty else { return }
        // Asynchronous: matches arrive page by page through the delegate.
        document.beginFindString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
    }

    func didMatchString(_ instance: PDFSelection) {
        instance.color = NSColor.findHighlightColor.withAlphaComponent(0.45)
        matches.append(instance)
        if matchIndex < 0 { select(0) } else { updateCount() }
        if matches.count % 25 == 0 || matches.count < 25 { pdfView.highlightedSelections = matches }
    }

    @objc private func findEnded(_ note: Notification) {
        guard (note.object as? PDFDocument) === pdfView.document, !findBar.isHidden else { return }
        pdfView.highlightedSelections = matches.isEmpty ? nil : matches
        updateCount()
        if matches.isEmpty, !findField.stringValue.isEmpty { findCount.stringValue = "Not found" }
    }

    private func updateCount() {
        findCount.stringValue = matches.isEmpty ? "" : "\(matchIndex + 1) of \(matches.count)"
        needsLayout = true
    }

    private func select(_ index: Int) {
        guard !matches.isEmpty else { NSSound.beep(); return }
        matchIndex = (index + matches.count) % matches.count
        let selection = matches[matchIndex]
        pdfView.setCurrentSelection(selection, animate: false)
        pdfView.go(to: selection)
        updateCount()
    }

    @objc func findNext() { select(matchIndex + 1) }
    @objc func findPrevious() { select(matchIndex - 1) }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            if matches.isEmpty { findChanged() }
            else if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { findPrevious() } else { findNext() }
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            hideFind()
            return true
        default:
            return false
        }
    }
}

/// PDFKit's view with Catalog's keys: ⌘+ / ⌘− zoom, ⌘0 fits the width
/// again, ⌘F finds; its menu adds the media actions images have.
final class CatalogPDFView: PDFView {
    var onFind: (() -> Void)?
    var fileURL: (() -> URL?)?

    /// PDFKit's scroll view would inset itself for the window's (hidden)
    /// title bar, which pushes the first page's top out of sight; the tab
    /// bar already sits above this view.
    static func scrollViews(in view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { ($0 as? NSScrollView).map { [$0] } ?? scrollViews(in: $0) }
    }

    func fixInsets() {
        for scroll in Self.scrollViews(in: self) {
            scroll.automaticallyAdjustsContentInsets = false
            scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 0, right: 0)
        }
        clearBackdrop()
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        clearBackdrop()
    }
    required init?(coder: NSCoder) { fatalError() }

    /// A clear `backgroundColor` isn't enough: PDFKit's own scroll view
    /// still draws its background (an opaque system gray, near white in
    /// light appearances), hiding the theme's backdrop around the pages.
    /// The pages keep their own white and shadow.
    func clearBackdrop() {
        backgroundColor = .clear
        for scroll in Self.scrollViews(in: self) {
            scroll.drawsBackground = false
            scroll.contentView.drawsBackground = false
        }
    }

    /// Whether anything of PDFKit's still paints over the backdrop.
    var drawsOwnBackdrop: Bool {
        Self.scrollViews(in: self).contains { $0.drawsBackground || $0.contentView.drawsBackground }
    }

    private var isFocused: Bool {
        guard let responder = window?.firstResponder as? NSView else { return false }
        return responder === self || responder.isDescendant(of: self)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard isFocused, flags.contains(.command), flags.isDisjoint(with: [.control, .option]),
              let key = event.charactersIgnoringModifiers else { return super.performKeyEquivalent(with: event) }
        switch key {
        case "=", "+": zoomIn(nil); return true
        case "-", "_": zoomOut(nil); return true
        case "0" where !flags.contains(.shift): autoScales = true; return true
        default: return super.performKeyEquivalent(with: event)
        }
    }

    /// The Format menu's Bigger and Smaller Text zoom a PDF instead.
    @objc func increaseFontSize(_ sender: Any?) { zoomIn(sender) }
    @objc func decreaseFontSize(_ sender: Any?) { zoomOut(sender) }

    @objc func performFindPanelAction(_ sender: Any?) {
        if let item = sender as? NSMenuItem, item.tag != NSTextFinder.Action.showFindInterface.rawValue,
           item.tag != NSTextFinder.Action.setSearchString.rawValue { return }
        onFind?()
    }

    /// PDFView validates its own items privately; ours are answered here
    /// and the rest go on to its implementation, when it has one.
    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(increaseFontSize(_:)), #selector(decreaseFontSize(_:)): return document != nil
        case #selector(performFindPanelAction(_:)):
            return document != nil && item.tag == NSTextFinder.Action.showFindInterface.rawValue
        default:
            let selector = #selector(NSMenuItemValidation.validateMenuItem(_:))
            guard PDFView.instancesRespond(to: selector), let implementation = class_getMethodImplementation(PDFView.self, selector) else { return true }
            typealias Validate = @convention(c) (AnyObject, Selector, NSMenuItem) -> Bool
            return unsafeBitCast(implementation, to: Validate.self)(self, selector, item)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let menu = super.menu(for: event) ?? NSMenu()
        if let url = fileURL?() {
            let items = ImageClipboard.menuItems(for: url)
            if !items.isEmpty {
                if !menu.items.isEmpty { menu.addItem(.separator()) }
                items.forEach(menu.addItem)
            }
        }
        return menu.items.isEmpty ? nil : menu
    }
}
