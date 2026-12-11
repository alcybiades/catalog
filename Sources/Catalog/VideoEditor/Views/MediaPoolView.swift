import AppKit
import UniformTypeIdentifiers

extension EditorPasteboard {
    /// Pasteboard items for dragging pool media out: each carries its file
    /// URL (for Finder and other apps), and the first also carries every
    /// dragged id as `EditorPasteboard.media` (a JSON array of strings), which
    /// the timeline reads with `mediaIDs(from:)`.
    static func items(for media: [MediaRef]) -> [NSPasteboardItem] {
        let ids = (try? JSONEncoder().encode(media.map(\.id))) ?? Data("[]".utf8)
        return media.enumerated().map { index, ref in
            let item = NSPasteboardItem()
            if index == 0 { item.setData(ids, forType: Self.media) }
            item.setString(ref.url.absoluteString, forType: .fileURL)
            return item
        }
    }

    /// Writes pool media to a pasteboard (as a drag does).
    static func write(_ media: [MediaRef], to pasteboard: NSPasteboard) {
        pasteboard.clearContents()
        pasteboard.writeObjects(items(for: media))
    }

    /// The pool ids on a pasteboard, if it holds pool media.
    static func mediaIDs(from pasteboard: NSPasteboard) -> [String]? {
        guard let data = pasteboard.data(forType: Self.media) else { return nil }
        return try? JSONDecoder().decode([String].self, from: data)
    }

    /// Media files on a pasteboard (from Finder, Catalog's sidebar or icon
    /// browser): videos, sounds and stills, not projects or folders.
    static func mediaFileURLs(from pasteboard: NSPasteboard) -> [URL] {
        let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.filter { [.video, .audio, .image].contains(FileKind.classify($0)) }
    }
}

/// The media pool: the project's media as a grid of thumbnails, with names,
/// durations and offline states. Import with the button, by dropping files
/// (Finder, Catalog's sidebar or icon browser), drag items out to the
/// timeline (or Finder), skim a thumbnail by hovering across it. Delete
/// removes the selection (asking first when clips use it); the context menu
/// reveals, relinks or removes. Caches (thumbnails, waveforms, scrub audio)
/// fill in the background, with a thin progress line under each tile.
final class MediaPoolView: NSView, ThemeRefreshing {
    let session: EditorSession
    private let header = NSView()
    private let titleLabel = NSTextField(labelWithString: "Media Pool")
    private let statusLabel = NSTextField(labelWithString: "")
    private let importButton = NSButton()
    private let scrollView = NSScrollView()
    let grid: MediaPoolGrid
    private var prepareTasks: [String: Task<Void, Never>] = [:]
    private var prepared: Set<String> = []
    static let headerHeight: CGFloat = 30

    init(session: EditorSession) {
        self.session = session
        grid = MediaPoolGrid(session: session)
        super.init(frame: .zero)
        wantsLayer = true
        titleLabel.font = .systemFont(ofSize: 11.5, weight: .semibold)
        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.lineBreakMode = .byTruncatingTail
        importButton.image = NSImage(systemSymbolName: "plus", accessibilityDescription: "Import Media")
        importButton.isBordered = false
        importButton.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        importButton.toolTip = "Import Media…"
        importButton.target = self
        importButton.action = #selector(importMedia(_:))
        importButton.refusesFirstResponder = true
        for view in [titleLabel, statusLabel, importButton] { header.addSubview(view) }
        addSubview(header)
        scrollView.documentView = grid
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.contentView.postsFrameChangedNotifications = true
        addSubview(scrollView)
        NotificationCenter.default.addObserver(self, selector: #selector(clipResized), name: NSView.frameDidChangeNotification, object: scrollView.contentView)
        registerForDraggedTypes([.fileURL])
        grid.onImport = { [weak self] urls in self?.importFiles(urls) }
        grid.onRemove = { [weak self] ids in self?.remove(ids) }
        grid.onRelink = { [weak self] id in self?.relink(id) }
        applyTheme()
        observe()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }

    func applyTheme() {
        titleLabel.textColor = Theme.foreground.withAlphaComponent(0.85)
        statusLabel.textColor = Theme.secondary
        importButton.contentTintColor = Theme.foreground
        grid.applyTheme()
    }

    /// Stops background cache work (the window is closing).
    func tearDown() {
        for task in prepareTasks.values { task.cancel() }
        prepareTasks.removeAll()
        grid.tearDown()
    }

    override func layout() {
        super.layout()
        header.frame = NSRect(x: 0, y: 0, width: bounds.width, height: Self.headerHeight)
        titleLabel.sizeToFit()
        titleLabel.frame.origin = NSPoint(x: 12, y: ((Self.headerHeight - titleLabel.frame.height) / 2).rounded())
        importButton.frame = NSRect(x: bounds.width - 34, y: (Self.headerHeight - 24) / 2, width: 24, height: 24)
        let statusX = titleLabel.frame.maxX + 8
        statusLabel.frame = NSRect(x: statusX, y: titleLabel.frame.minY, width: max(0, importButton.frame.minX - statusX - 6), height: titleLabel.frame.height)
        scrollView.frame = NSRect(x: 0, y: Self.headerHeight, width: bounds.width, height: max(0, bounds.height - Self.headerHeight))
        grid.fit(width: scrollView.contentSize.width, minHeight: scrollView.contentSize.height)
    }

    @objc private func clipResized() {
        grid.fit(width: scrollView.contentSize.width, minHeight: scrollView.contentSize.height)
    }

    // MARK: Observation

    private func observe() {
        withObservationTracking {
            _ = session.project.media
            _ = session.offlineMedia
            _ = session.mediaGeneration
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.reload()
                    self.observe()
                }
            }
        }
        reload()
    }

    private func reload() {
        grid.reload()
        startPreparing()
        updateStatus()
        needsLayout = true
    }

    private func updateStatus() {
        let count = session.project.media.count
        let preparing = prepareTasks.count
        var parts = [count == 1 ? "1 item" : "\(count) items"]
        if preparing > 0 { parts.append("preparing \(preparing)…") }
        statusLabel.stringValue = parts.joined(separator: " · ")
    }

    /// Fills each item's caches in the background, once per window.
    private func startPreparing() {
        let media = session.project.media
        let ids = Set(media.map(\.id))
        for (id, task) in prepareTasks where !ids.contains(id) { task.cancel(); prepareTasks[id] = nil }
        let library = session.library
        let sampleRate = session.project.settings.sampleRate
        for ref in media where !prepared.contains(ref.id + ref.path) && prepareTasks[ref.id] == nil && session.offlineMedia[ref.id] == nil {
            guard FileManager.default.fileExists(atPath: ref.path) else { continue }
            let key = ref.id + ref.path
            prepareTasks[ref.id] = Task { [weak self] in
                do {
                    for try await progress in library.prepare(ref, sampleRate: sampleRate) {
                        self?.grid.setProgress(progress, for: ref.id)
                    }
                } catch {}
                guard let self, !Task.isCancelled else { return }
                self.prepared.insert(key)
                self.prepareTasks[ref.id] = nil
                self.grid.setProgress(nil, for: ref.id)
                self.updateStatus()
            }
        }
        updateStatus()
    }

    // MARK: Import

    @objc func importMedia(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .audio, .image]
        panel.prompt = "Import"
        panel.message = "Choose video, audio or still image files to add to the media pool."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK else { return }
            self?.importFiles(panel.urls)
        }
    }

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.session.importMedia(urls)
                self.grid.select(Set(result.diff.added(.media)))
            } catch {
                self.session.notice = "Couldn't import: \(error.localizedDescription)"
            }
        }
    }

    // MARK: Drop

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { dropOperation(sender) }
    override func draggingExited(_ sender: NSDraggingInfo?) { grid.dropHighlight = false }

    private func dropOperation(_ sender: NSDraggingInfo) -> NSDragOperation {
        // Our own items dragged back in: nothing to do.
        let pasteboard = sender.draggingPasteboard
        guard EditorPasteboard.mediaIDs(from: pasteboard) == nil, !EditorPasteboard.mediaFileURLs(from: pasteboard).isEmpty else {
            grid.dropHighlight = false
            return []
        }
        grid.dropHighlight = true
        return .copy
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        grid.dropHighlight = false
        let urls = EditorPasteboard.mediaFileURLs(from: sender.draggingPasteboard)
        guard !urls.isEmpty, EditorPasteboard.mediaIDs(from: sender.draggingPasteboard) == nil else { return false }
        importFiles(urls)
        return true
    }

    // MARK: Remove and relink

    func remove(_ ids: Set<String>) {
        guard !ids.isEmpty else { return }
        let project = session.project
        let used = project.trackAddresses.flatMap { project[track: $0].clips }.filter { ids.contains($0.mediaID) }
        let apply = { [weak self] in
            guard let self else { return }
            do { try self.session.apply(.removeMedia(ids: Array(ids))) } catch { self.session.notice = error.localizedDescription }
        }
        guard !used.isEmpty, let window else { apply(); return }
        let alert = NSAlert()
        let names = project.media.filter { ids.contains($0.id) }.map(\.name)
        alert.messageText = ids.count == 1 ? "Remove “\(names.first ?? "")” from the project?" : "Remove \(ids.count) items from the project?"
        alert.informativeText = used.count == 1 ? "One clip on the timeline uses it and will be removed too. You can undo this."
            : "\(used.count) clips on the timeline use \(ids.count == 1 ? "it" : "them") and will be removed too. You can undo this."
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { apply() }
        }
    }

    func relink(_ id: String) {
        guard let window, let media = session.project.media(id) else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = media.kind == .audio ? [.audio, .movie] : media.kind == .image ? [.image] : [.movie]
        panel.directoryURL = media.url.deletingLastPathComponent()
        panel.prompt = "Relink"
        panel.message = "Choose the file for “\(media.name)”."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            Task { [weak self] in
                guard let self else { return }
                do {
                    var probed = try await MediaLibrary.probe(url)
                    probed.id = id
                    try self.session.apply(.relinkMedia(media: probed))
                } catch {
                    self.session.notice = "Couldn't relink \(media.name): \(error.localizedDescription)"
                }
            }
        }
    }
}

/// The pool's grid of tiles (the scroll view's document).
final class MediaPoolGrid: NSView, NSDraggingSource {
    let session: EditorSession
    private(set) var tiles: [MediaTile] = []
    private(set) var selection: Set<String> = [] { didSet { tiles.forEach { $0.isSelected = selection.contains($0.media.id) } } }
    private var anchor: String?
    var onImport: (([URL]) -> Void)?
    var onRemove: ((Set<String>) -> Void)?
    var onRelink: ((String) -> Void)?
    var dropHighlight = false { didSet { if dropHighlight != oldValue { needsDisplay = true } } }
    private let emptyLabel = NSTextField(wrappingLabelWithString: "Drop video, audio or still files here, or click + to import.")
    private var mouseDownPoint: NSPoint?
    private var mouseDownTile: MediaTile?
    private var width: CGFloat = 0
    private var minHeight: CGFloat = 0

    static let tileWidth: CGFloat = 128
    static let spacing: CGFloat = 10

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
        wantsLayer = true
        emptyLabel.alignment = .center
        emptyLabel.font = .systemFont(ofSize: 12)
        addSubview(emptyLabel)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    func applyTheme() {
        emptyLabel.textColor = Theme.secondary
        tiles.forEach { $0.applyTheme() }
        needsDisplay = true
    }

    func tearDown() { tiles.forEach { $0.tearDown() } }

    func reload() {
        let media = session.project.media
        var byID = Dictionary(tiles.map { ($0.media.id, $0) }, uniquingKeysWith: { first, _ in first })
        var next: [MediaTile] = []
        for ref in media {
            if let tile = byID.removeValue(forKey: ref.id) {
                tile.update(ref, offline: session.offlineMedia[ref.id])
                next.append(tile)
            } else {
                let tile = MediaTile(media: ref, library: session.library)
                tile.update(ref, offline: session.offlineMedia[ref.id])
                addSubview(tile)
                next.append(tile)
            }
        }
        for tile in byID.values { tile.tearDown(); tile.removeFromSuperview() }
        tiles = next
        selection = selection.filter { id in media.contains { $0.id == id } }
        emptyLabel.isHidden = !media.isEmpty
        layoutTiles()
    }

    func select(_ ids: Set<String>) { selection = ids; anchor = ids.first }

    func setProgress(_ progress: Double?, for id: String) {
        tiles.first { $0.media.id == id }?.progress = progress
    }

    func fit(width: CGFloat, minHeight: CGFloat) {
        self.width = width
        self.minHeight = minHeight
        layoutTiles()
    }

    private func layoutTiles() {
        let spacing = Self.spacing
        // The nearest column count to the nominal tile width (not the most
        // that fit), so a narrow pool doesn't jump to one huge column.
        let columns = max(1, min(Int(((width - spacing) / (Self.tileWidth + spacing)).rounded()), Int((width - spacing) / (100 + spacing))))
        let tileWidth = floor((width - spacing * CGFloat(columns + 1)) / CGFloat(columns))
        let tileHeight = MediaTile.height(forWidth: tileWidth)
        for (index, tile) in tiles.enumerated() {
            let column = index % columns, row = index / columns
            tile.frame = NSRect(x: spacing + CGFloat(column) * (tileWidth + spacing), y: spacing + CGFloat(row) * (tileHeight + spacing),
                                width: tileWidth, height: tileHeight)
        }
        let rows = (tiles.count + columns - 1) / columns
        let height = max(minHeight, spacing + CGFloat(rows) * (tileHeight + spacing))
        setFrameSize(NSSize(width: width, height: height))
        emptyLabel.frame = NSRect(x: 16, y: max(20, minHeight / 2 - 30), width: max(0, width - 32), height: 60)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard dropHighlight else { return }
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 3, dy: 3), xRadius: 8, yRadius: 8)
        NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
        path.fill()
        NSColor.controlAccentColor.setStroke()
        path.lineWidth = 2
        path.stroke()
    }

    private func tile(at point: NSPoint) -> MediaTile? { tiles.first { $0.frame.contains(point) } }

    // MARK: Selection

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        mouseDownPoint = point
        guard let tile = tile(at: point) else {
            if !event.modifierFlags.contains(.command) { selection = [] }
            mouseDownTile = nil
            return
        }
        mouseDownTile = tile
        let id = tile.media.id
        if event.modifierFlags.contains(.command) {
            if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
            anchor = id
        } else if event.modifierFlags.contains(.shift), let anchor, let from = tiles.firstIndex(where: { $0.media.id == anchor }),
                  let to = tiles.firstIndex(of: tile) {
            selection = Set(tiles[min(from, to)...max(from, to)].map(\.media.id))
        } else if !selection.contains(id) {
            selection = [id]
            anchor = id
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let start = mouseDownPoint, let tile = mouseDownTile else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard hypot(point.x - start.x, point.y - start.y) > 4 else { return }
        mouseDownPoint = nil
        let dragged = selection.contains(tile.media.id) ? tiles.filter { selection.contains($0.media.id) } : [tile]
        let items = EditorPasteboard.items(for: dragged.map(\.media))
        var draggingItems: [NSDraggingItem] = []
        for (index, item) in items.enumerated() {
            let source = dragged[index]
            let draggingItem = NSDraggingItem(pasteboardWriter: item)
            let image = source.dragImage()
            draggingItem.setDraggingFrame(NSRect(origin: NSPoint(x: source.frame.minX + CGFloat(index) * 6, y: source.frame.minY + CGFloat(index) * 6),
                                                 size: image.size), contents: image)
            draggingItems.append(draggingItem)
        }
        beginDraggingSession(with: draggingItems, event: event, source: self)
    }

    override func mouseUp(with event: NSEvent) {
        // A plain click (no drag) on a tile in a larger selection selects just it.
        if mouseDownPoint != nil, let tile = mouseDownTile, !event.modifierFlags.contains(.command), !event.modifierFlags.contains(.shift) {
            selection = [tile.media.id]
            anchor = tile.media.id
        }
        mouseDownPoint = nil
        mouseDownTile = nil
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .withinApplication ? [.copy, .generic] : .copy
    }

    override func selectAll(_ sender: Any?) { selection = Set(tiles.map(\.media.id)) }

    @objc func delete(_ sender: Any?) { onRemove?(selection) }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 { onRemove?(selection); return }
        super.keyDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        guard let tile = tile(at: point) else { return nil }
        if !selection.contains(tile.media.id) { selection = [tile.media.id]; anchor = tile.media.id }
        let menu = NSMenu()
        let reveal = NSMenuItem(title: "Reveal in Finder", action: #selector(revealSelection), keyEquivalent: "")
        reveal.target = self
        menu.addItem(reveal)
        if selection.count == 1 {
            let relink = NSMenuItem(title: "Relink…", action: #selector(relinkSelection), keyEquivalent: "")
            relink.target = self
            menu.addItem(relink)
        }
        menu.addItem(.separator())
        let remove = NSMenuItem(title: selection.count == 1 ? "Remove" : "Remove \(selection.count) Items", action: #selector(removeSelection), keyEquivalent: "")
        remove.target = self
        menu.addItem(remove)
        return menu
    }

    @objc private func revealSelection() {
        let urls = tiles.filter { selection.contains($0.media.id) }.map(\.media.url).filter { FileManager.default.fileExists(atPath: $0.path) }
        if urls.isEmpty { NSSound.beep() } else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }

    @objc private func relinkSelection() { if let id = selection.first { onRelink?(id) } }
    @objc private func removeSelection() { onRemove?(selection) }
}

/// One pool item: thumbnail (skimmed by hovering), name, duration badge,
/// offline stripes, and a thin cache-progress line.
final class MediaTile: NSView {
    private(set) var media: MediaRef
    private let library: MediaLibrary
    private let thumbnail = CALayer()
    private let nameLabel = NSTextField(labelWithString: "")
    private let badge = NSTextField(labelWithString: "")
    private let badgeBackground = CALayer()
    private let progressLayer = CALayer()
    private let skimLine = CALayer()
    private let offlineLabel = NSTextField(labelWithString: "Offline")
    private var offline: String?
    private var skimTask: Task<Void, Never>?
    private var skimToken = 0
    private var poster: CGImage?
    var isSelected = false { didSet { applyTheme() } }
    var progress: Double? { didSet { needsLayout = true } }

    static func height(forWidth width: CGFloat) -> CGFloat { (width * 9 / 16).rounded() + 22 }

    init(media: MediaRef, library: MediaLibrary) {
        self.media = media
        self.library = library
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.cornerCurve = .continuous
        thumbnail.cornerRadius = 5
        thumbnail.masksToBounds = true
        thumbnail.contentsGravity = .resizeAspectFill
        thumbnail.actions = ["contents": NSNull(), "bounds": NSNull(), "position": NSNull()]
        layer?.addSublayer(thumbnail)
        badgeBackground.cornerRadius = 4
        badgeBackground.backgroundColor = NSColor.black.withAlphaComponent(0.62).cgColor
        thumbnail.addSublayer(badgeBackground)
        progressLayer.backgroundColor = NSColor.controlAccentColor.cgColor
        progressLayer.actions = ["bounds": NSNull(), "position": NSNull()]
        thumbnail.addSublayer(progressLayer)
        skimLine.backgroundColor = NSColor.systemRed.cgColor
        skimLine.isHidden = true
        skimLine.actions = ["position": NSNull(), "bounds": NSNull(), "hidden": NSNull()]
        thumbnail.addSublayer(skimLine)
        nameLabel.font = .systemFont(ofSize: 11)
        nameLabel.lineBreakMode = .byTruncatingMiddle
        badge.font = .monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        badge.textColor = .white
        offlineLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        offlineLabel.textColor = .white
        offlineLabel.isHidden = true
        addSubview(nameLabel)
        addSubview(badge)
        addSubview(offlineLabel)
        applyTheme()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func tearDown() { skimTask?.cancel() }

    func update(_ media: MediaRef, offline: String?) {
        let changed = media != self.media || poster == nil
        self.media = media
        self.offline = offline
        nameLabel.stringValue = media.name
        toolTip = offline.map { "\(media.path)\n\($0)" } ?? media.path
        badge.stringValue = media.kind == .image ? "Still" : Self.duration(media.duration)
        offlineLabel.isHidden = offline == nil
        if changed { loadPoster() }
        applyTheme()
        needsLayout = true
    }

    /// 1:05, or 1:02:03 for an hour or more.
    static func duration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded(.up))
        let (h, m, s) = (total / 3600, (total / 60) % 60, total % 60)
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    func applyTheme() {
        let dark = Theme.palette.isDark
        layer?.backgroundColor = isSelected ? NSColor.controlAccentColor.withAlphaComponent(dark ? 0.35 : 0.22).cgColor : NSColor.clear.cgColor
        nameLabel.textColor = Theme.foreground.withAlphaComponent(0.85)
        if poster == nil || offline != nil {
            thumbnail.backgroundColor = offline != nil ? NSColor(calibratedRed: 0.55, green: 0.16, blue: 0.16, alpha: 1).cgColor
                : (dark ? NSColor.white.withAlphaComponent(0.06) : NSColor.black.withAlphaComponent(0.06)).cgColor
        } else {
            thumbnail.backgroundColor = NSColor.black.cgColor
        }
        if offline != nil { thumbnail.contents = nil; thumbnail.backgroundColor = Self.stripes.map { NSColor(patternImage: NSImage(cgImage: $0, size: NSSize(width: 8, height: 8))).cgColor } ?? thumbnail.backgroundColor }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let inset: CGFloat = 4
        let width = bounds.width - inset * 2
        let height = (width * 9 / 16).rounded()
        // A flipped view's layers are flipped too (geometryFlipped): y from the top throughout.
        thumbnail.frame = CGRect(x: inset, y: inset, width: width, height: height)
        nameLabel.frame = NSRect(x: inset + 1, y: height + inset + 3, width: width - 2, height: 15)
        let badgeSize = badge.fittingSize
        badge.frame = NSRect(x: inset + width - badgeSize.width - 6, y: inset + height - badgeSize.height - 5, width: badgeSize.width, height: badgeSize.height)
        badgeBackground.frame = CGRect(x: width - badgeSize.width - 9, y: height - badgeSize.height - 6, width: badgeSize.width + 6, height: badgeSize.height + 2)
        let offlineSize = offlineLabel.fittingSize
        offlineLabel.frame = NSRect(x: inset + (width - offlineSize.width) / 2, y: inset + (height - offlineSize.height) / 2,
                                    width: offlineSize.width, height: offlineSize.height)
        if let progress, progress < 1 {
            progressLayer.isHidden = false
            progressLayer.frame = CGRect(x: 0, y: height - 2, width: width * max(0.02, progress), height: 2)
        } else {
            progressLayer.isHidden = true
        }
        CATransaction.commit()
    }

    private func loadPoster() {
        guard media.hasVideo, offline == nil else {
            poster = nil
            thumbnail.contents = media.kind == .audio ? Self.audioGlyph : nil
            thumbnail.contentsGravity = media.kind == .audio ? .center : .resizeAspectFill
            return
        }
        let media = self.media, library = self.library
        skimTask?.cancel()
        skimTask = Task { [weak self] in
            guard let image = try? await library.thumbnail(media, at: Self.posterTime(media), height: 192).decodedOffMain(), !Task.isCancelled else { return }
            self?.poster = image
            self?.thumbnail.contents = image
            self?.applyTheme()
        }
    }

    // MARK: Skimming

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        guard media.hasVideo, !media.isUnbounded, offline == nil, media.duration > 0 else { return }
        let point = convert(event.locationInWindow, from: nil)
        let fraction = max(0, min(1, (point.x - thumbnail.frame.minX) / max(1, thumbnail.frame.width)))
        skim(to: fraction)
    }

    override func mouseExited(with event: NSEvent) {
        skimToken += 1
        skimLine.isHidden = true
        if let poster { thumbnail.contents = poster }
    }

    func skim(to fraction: Double) {
        skimToken += 1
        let token = skimToken
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        skimLine.isHidden = false
        skimLine.frame = CGRect(x: thumbnail.bounds.width * fraction - 0.5, y: 0, width: 1, height: thumbnail.bounds.height)
        CATransaction.commit()
        let media = self.media, library = self.library
        Task { [weak self] in
            guard let image = try? await library.thumbnail(media, at: fraction * media.duration, height: 192).decodedOffMain() else { return }
            guard let self, self.skimToken == token else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.thumbnail.contents = image
            CATransaction.commit()
        }
    }

    func dragImage() -> NSImage {
        let size = NSSize(width: thumbnail.frame.width, height: thumbnail.frame.height)
        let image = NSImage(size: size)
        image.lockFocus()
        if let poster, let context = NSGraphicsContext.current?.cgContext {
            context.setAlpha(0.85)
            context.draw(poster, in: CGRect(origin: .zero, size: size))
        } else {
            NSColor.gray.withAlphaComponent(0.5).setFill()
            NSBezierPath(roundedRect: NSRect(origin: .zero, size: size), xRadius: 5, yRadius: 5).fill()
        }
        image.unlockFocus()
        return image
    }

    /// The poster frame: a moment in (first frames are often black), at most a second.
    static func posterTime(_ media: MediaRef) -> Double { media.isUnbounded ? 0 : min(1, media.duration * 0.25) }

    private static let stripes: CGImage? = {
        let size = 16
        guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(NSColor(calibratedRed: 0.55, green: 0.16, blue: 0.16, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        context.setStrokeColor(NSColor(calibratedRed: 0.72, green: 0.24, blue: 0.24, alpha: 1).cgColor)
        context.setLineWidth(4)
        context.move(to: CGPoint(x: -4, y: -4)); context.addLine(to: CGPoint(x: 20, y: 20))
        context.strokePath()
        return context.makeImage()
    }()

    private static let audioGlyph: CGImage? = {
        let image = NSImage(systemSymbolName: "waveform", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 28, weight: .regular))
        var rect = NSRect(x: 0, y: 0, width: 64, height: 40)
        guard let image else { return nil }
        let tinted = NSImage(size: rect.size, flipped: false) { bounds in
            image.draw(in: NSRect(x: (bounds.width - image.size.width) / 2, y: (bounds.height - image.size.height) / 2,
                                  width: image.size.width, height: image.size.height))
            NSColor.systemGreen.set()
            bounds.fill(using: .sourceAtop)
            return true
        }
        return tinted.cgImage(forProposedRect: &rect, context: nil, hints: nil)
    }()
}

extension CGImage {
    /// The image drawn into a bitmap on a background thread, so Core
    /// Animation doesn't decode the JPEG on the main thread when it commits.
    func decodedOffMain() async -> CGImage {
        let image = self
        return await Task.detached(priority: .userInitiated) { () -> CGImage in
            guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return image }
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
            return context.makeImage() ?? image
        }.value
    }
}
