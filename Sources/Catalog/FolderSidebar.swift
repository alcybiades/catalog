import AppKit
import QuartzCore

final class FolderSidebar: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, ThemeRefreshing {
    var onRefresh: (() -> Void)?
    var onOpen: ((URL) -> Void)?
    var onToggleSidebar: (() -> Void)?
    var onBrowse: (() -> Void)?
    private let outline = SidebarOutlineView()
    private let scroll = SidebarScrollView()
    private let toggle = SidebarIconButton()
    private let browseButton = SidebarIconButton()
    /// The browsed folder's path, in the lower-left corner.
    private let pathIcon = NSImageView()
    private let pathLabel = NSTextField(labelWithString: "")
    private var root: FileNode?
    /// The collapse toggle's x: just past the window buttons.
    var leadingInset = TabBarView.cornerPadding { didSet { needsLayout = true } }
    var rootURL: URL? { root?.url }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        // The sidebar reaches the window's top edge and owns its controls,
        // laid out on the tab row's centerline (cornerPadding + 31pt row).
        for (button, symbol, label, action) in [
            (toggle, "sidebar.left", "Collapse sidebar", #selector(collapse)),
            (browseButton, FileBrowser.symbol, "Show as Icons", #selector(browse)),
        ] {
            SidebarIconButton.configure(button, symbol: symbol, label: label, target: self, action: action)
            addSubview(button)
        }
        toggle.chevronName = "chevron.left"
        refreshControls()
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("files"))
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.headerView = nil
        outline.rowHeight = 25
        outline.intercellSpacing = NSSize(width: 0, height: 0)
        outline.indentationPerLevel = 13
        outline.backgroundColor = .clear
        outline.style = .plain
        outline.dataSource = self
        outline.delegate = self
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        outline.setDraggingSourceOperationMask([.copy, .generic], forLocal: true)
        outline.target = self
        outline.action = #selector(clicked)
        outline.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        scroll.documentView = outline
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        addSubview(scroll)
        outline.contextMenu = { [weak self] in self?.contextMenu() }
        scroll.contextMenu = { [weak self] in self?.contextMenu() }
        pathIcon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: nil)
        pathIcon.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        pathIcon.contentTintColor = Theme.secondary
        pathLabel.textColor = Theme.secondary
        pathLabel.lineBreakMode = .byTruncatingHead
        pathLabel.font = Theme.interfaceFont(size: 10.5)
        addSubview(pathIcon)
        addSubview(pathLabel)
        NotificationCenter.default.addObserver(self, selector: #selector(workspaceChanged(_:)), name: Workspace.didChangeNotification, object: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let rowY = bounds.height - TabBarView.cornerPadding - 31
        toggle.frame = NSRect(x: leadingInset, y: rowY, width: 30, height: 31)
        browseButton.frame = NSRect(x: bounds.width - FileBrowser.toggleInset - 30, y: rowY, width: 30, height: 31)
        let controlsHeight = TabBarView.cornerPadding + 31 + 8
        let footerHeight: CGFloat = 30
        pathIcon.frame = NSRect(x: 14, y: 9, width: 14, height: 13)
        let labelHeight = ceil(pathLabel.intrinsicContentSize.height)
        pathLabel.frame = NSRect(x: 32, y: 15.5 - labelHeight / 2, width: max(0, bounds.width - 46), height: labelHeight)
        // Extra trailing inset keeps rows clear of the resize divider.
        scroll.frame = bounds.width < 16 ? .zero : NSRect(x: 6, y: footerHeight, width: bounds.width - 16,
                                                          height: max(0, bounds.height - controlsHeight - footerHeight))
    }
    func fadeInContents() {
        SidebarTransition.fadeIn([browseButton, scroll, pathIcon, pathLabel])
    }
    func applyTheme() {
        refreshControls()
        outline.reloadData()
        updateRootActions()
    }
    private func refreshControls() {
        toggle.contentTintColor = Theme.secondary
        browseButton.contentTintColor = Theme.secondary
        pathIcon.contentTintColor = Theme.secondary
        pathLabel.textColor = Theme.secondary
        [toggle, browseButton].forEach { $0.needsDisplay = true }
    }
    @objc private func collapse() { onToggleSidebar?() }
    @objc private func browse() { onBrowse?() }
    func setRoot(_ url: URL) {
        let expanded = Set((0..<outline.numberOfRows).compactMap { row -> String? in
            guard let node = outline.item(atRow: row) as? FileNode, outline.isItemExpanded(node) else { return nil }
            return node.url.path
        })
        let sameRoot = root?.url.standardizedFileURL == url.standardizedFileURL
        let selected = (outline.item(atRow: outline.selectedRow) as? FileNode)?.url
        root = FileNode(url)
        pathLabel.stringValue = (url.path as NSString).abbreviatingWithTildeInPath
        pathLabel.toolTip = url.path
        outline.reloadData()
        if !sameRoot, let root { outline.expandItem(root) }
        var row = 0
        while row < outline.numberOfRows {
            if let node = outline.item(atRow: row) as? FileNode, expanded.contains(node.url.path) { outline.expandItem(node) }
            row += 1
        }
        if sameRoot, let selected { select(selected) }
        updateRootActions()
    }
    /// The workspace watcher applies filesystem changes as they happen, so
    /// window activation and post-operation nudges have nothing to rescan.
    /// Whether a `Workspace` watches `root`; ~/Documents, browsed without
    /// one, re-lists on activation instead.
    var isWatched = true
    @objc func refresh() {
        guard !isWatched, let root else { return }
        apply(Workspace.Change(root: Workspace.canonicalPath(root.url), directories: nil))
    }
    /// Explicit "Refresh Folder": re-list every loaded directory and rescan
    /// anything else showing this workspace.
    @objc private func reloadFolder() {
        guard let root else { return }
        Workspace.Change(root: Workspace.canonicalPath(root.url), directories: nil).post()
        onRefresh?()
    }
    @objc private func workspaceChanged(_ notification: Notification) {
        guard let change = notification.userInfo?["change"] as? Workspace.Change, let root,
              change.root == Workspace.canonicalPath(root.url) else { return }
        apply(change)
    }
    /// Updates changed directories in place, so expansion, selection and
    /// scroll position survive.
    private func apply(_ change: Workspace.Change) {
        guard let root else { return }
        // Listed children are already canonical; only the root's own
        // spelling may differ (e.g. /var vs /private/var).
        let prefix = root.url.path + "/"
        func path(_ node: FileNode) -> String {
            if node === root { return change.root }
            return node.url.path.hasPrefix(prefix) ? change.root + "/" + node.url.path.dropFirst(prefix.count) : node.url.path
        }
        var stale: [FileNode] = []
        func visit(_ node: FileNode) {
            guard let loaded = node.loadedChildren else { return }
            if change.affects(path: path(node)) { stale.append(node) }
            loaded.forEach(visit)
        }
        visit(root)
        guard !stale.isEmpty else { return }
        for node in stale {
            guard outline.row(forItem: node) >= 0, outline.isItemExpanded(node) else { node.invalidate(); continue }
            let before = children(node).map(\.url.path)
            node.reloadChildren()
            for step in children(node).map(\.url.path).difference(from: before) {
                switch step {
                case .remove(let offset, _, _): outline.removeItems(at: [offset], inParent: node, withAnimation: [])
                case .insert(let offset, _, _): outline.insertItems(at: [offset], inParent: node, withAnimation: [])
                }
            }
        }
        updateRootActions()
    }
    func refreshFont() {
        pathLabel.font = Theme.interfaceFont(size: 10.5)
        needsLayout = true
        outline.reloadData()
        updateRootActions()
    }
    var creationDirectory: URL? {
        guard let root else { return nil }
        guard let node = outline.item(atRow: outline.selectedRow) as? FileNode else { return root.url }
        return node.isDirectory ? node.url : node.url.deletingLastPathComponent()
    }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        // An image or video: copy it, or quote it into a note.
        if let node = outline.item(atRow: outline.selectedRow) as? FileNode, !node.isDirectory {
            let items = ImageClipboard.menuItems(for: node.url)
            items.forEach(menu.addItem)
            if !items.isEmpty { menu.addItem(.separator()) }
        }
        if let directory = creationDirectory {
            for (title, action) in [("New Folder…", #selector(newFolder(_:))), ("New File…", #selector(newFile(_:)))] {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = directory
            }
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "Refresh Folder", action: #selector(reloadFolder), keyEquivalent: "").target = self
        return menu
    }
    @objc private func newFolder(_ sender: Any?) { promptForItem(.folder, sender: sender) }
    @objc private func newFile(_ sender: Any?) { promptForItem(.file, sender: sender) }
    @objc private func newMarkdown(_ sender: Any?) { promptForItem(.markdown, sender: sender) }

    private func promptForItem(_ kind: WorkspaceItemKind, sender: Any?) {
        guard let window,
              let directory = (sender as? NSMenuItem)?.representedObject as? URL ?? creationDirectory else { return }
        let alert = NSAlert()
        alert.messageText = kind == .folder ? "New Folder" : (kind == .markdown ? "New Markdown" : "New File")
        alert.informativeText = "Create in \(directory.lastPathComponent)"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        let field = NSTextField(string: kind == .folder ? "Untitled Folder" : "Untitled.md")
        field.frame = NSRect(x: 0, y: 0, width: 320, height: 24)
        field.setAccessibilityLabel("Name")
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn, let self else { return }
            do {
                let url = try kind.create(named: field.stringValue, in: directory)
                // Reveal it now rather than after the watcher's report.
                if let root = self.root {
                    self.apply(Workspace.Change(root: Workspace.canonicalPath(root.url), directories: [Workspace.canonicalPath(directory)]))
                }
                self.reveal(url)
                if kind != .folder { self.onOpen?(url) }
            } catch {
                let errorAlert = NSAlert(error: error)
                errorAlert.beginSheetModal(for: window)
            }
        }
        field.selectText(nil)
        if kind != .folder, let editor = field.currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: (field.stringValue as NSString).deletingPathExtension.utf16.count)
        }
    }

    private func select(_ url: URL) {
        for row in 0..<outline.numberOfRows {
            if (outline.item(atRow: row) as? FileNode)?.url.standardizedFileURL == url.standardizedFileURL {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                return
            }
        }
    }
    private func reveal(_ url: URL) {
        var row = 0
        while row < outline.numberOfRows {
            if let node = outline.item(atRow: row) as? FileNode, node.isDirectory,
               url.standardizedFileURL.path.hasPrefix(node.url.standardizedFileURL.path + "/") || url.standardizedFileURL == node.url.standardizedFileURL {
                outline.expandItem(node)
            }
            row += 1
        }
        select(url)
        outline.scrollRowToVisible(outline.selectedRow)
    }
    private func updateRootActions() {
        guard let root, let cell = outline.view(atColumn: 0, row: outline.row(forItem: root), makeIfNecessary: false) as? SidebarFileCell else { return }
        cell.showsActions = outline.isItemExpanded(root)
    }
    func outlineViewItemDidExpand(_ notification: Notification) { updateRootActions() }
    func outlineViewItemDidCollapse(_ notification: Notification) { updateRootActions() }
    private func children(_ item: Any?) -> [FileNode] {
        guard let node = item as? FileNode else { return root.map { [$0] } ?? [] }
        return node.children
    }
    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int { children(item).count }
    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any { children(item)[index] }
    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool { (item as? FileNode)?.isDirectory == true }
    /// Rows drag out as file URLs: into Finder, other apps, or the video editor's media pool.
    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        (item as? FileNode)?.url as NSURL?
    }
    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        SidebarRowView()
    }
    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? FileNode else { return nil }
        let isRoot = node === root
        let identifier = NSUserInterfaceItemIdentifier(isRoot ? "root" : "file")
        let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarFileCell ?? makeCell(identifier, isRoot: isRoot)
        let symbol: String
        switch node.isDirectory ? .folder : FileKind.classify(node.url) {
        case .folder: symbol = "folder"
        case .image: symbol = "photo"
        case .pdf: symbol = "doc.richtext"
        case .video: symbol = "film"
        case .audio: symbol = "waveform"
        case .videoProject: symbol = "film.stack"
        case .model: symbol = "cube"
        case .document: symbol = "doc.text"
        case .spreadsheet: symbol = "tablecells"
        default: symbol = "doc"
        }
        cell.imageView?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        cell.imageView?.contentTintColor = node.isDirectory ? (Theme.heading ?? Theme.foreground) : Theme.secondary
        cell.textField?.stringValue = node.url.lastPathComponent
        cell.textField?.font = Theme.interfaceFont(size: 13.5)
        cell.textField?.textColor = Theme.foreground.withAlphaComponent(0.85)
        cell.toolTip = node.url.path
        if isRoot { cell.showsActions = outline.isItemExpanded(node) }
        return cell
    }
    private func makeCell(_ identifier: NSUserInterfaceItemIdentifier, isRoot: Bool) -> SidebarFileCell {
        let cell = SidebarFileCell()
        cell.identifier = identifier
        let icon = NSImageView()
        let label = NSTextField(labelWithString: "")
        label.lineBreakMode = .byTruncatingMiddle
        cell.addSubview(icon); cell.addSubview(label)
        icon.translatesAutoresizingMaskIntoConstraints = false; label.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: cell.leadingAnchor), icon.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 15), icon.heightAnchor.constraint(equalToConstant: 15),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 7),
            label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])
        cell.textField = label; cell.imageView = icon
        cell.labelTrailing = label.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -4)
        cell.labelTrailing?.isActive = true
        if isRoot { cell.addActions(target: self, folderAction: #selector(newFolder(_:)), markdownAction: #selector(newMarkdown(_:))) }
        return cell
    }
    @objc private func clicked() {
        guard outline.clickedRow >= 0, let node = outline.item(atRow: outline.clickedRow) as? FileNode else { return }
        if node.isDirectory {
            if outline.isItemExpanded(node) { outline.collapseItem(node) } else { outline.expandItem(node) }
        } else { onOpen?(node.url) }
    }
}

/// Only this backdrop changes width. All interactive views use their final layout.
final class SidebarBackdrop: NSView, ThemeRefreshing {
    private let fill = CALayer()
    private let boundary = CALayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        fill.anchorPoint = .zero
        applyTheme()
        fill.addSublayer(boundary)
        layer?.addSublayer(fill)
        autoresizingMask = [.height]
    }
    required init?(coder: NSCoder) { fatalError() }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func applyTheme() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fill.backgroundColor = Theme.palette.sidebarFill.cgColor
        boundary.backgroundColor = Theme.wash.withAlphaComponent(0.07).cgColor
        CATransaction.commit()
    }

    func configure(expanded: Bool, width: CGFloat, height: CGFloat, animated: Bool) {
        let interruptedWidth = fill.animation(forKey: "reveal") != nil ? fill.presentation()?.frame.maxX : nil
        frame = NSRect(x: 0, y: 0, width: width, height: height)
        let minimumWidth = width * 0.2
        let destination = expanded ? width : 0
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // Slide a full-width fill through the clip view. Its child boundary
        // travels with it, keeping a constant one-point stroke at the edge.
        fill.bounds = NSRect(x: 0, y: 0, width: width, height: height)
        fill.position = NSPoint(x: destination - width, y: 0)
        boundary.frame = NSRect(x: width - 1, y: 0, width: 1, height: height)
        CATransaction.commit()
        fill.removeAnimation(forKey: "reveal")
        isHidden = !expanded && !animated
        if animated {
            let reveal = CABasicAnimation(keyPath: "position.x")
            reveal.fromValue = (interruptedWidth ?? (expanded ? minimumWidth : width)) - width
            reveal.toValue = destination - width
            reveal.duration = SidebarTransition.duration
            reveal.timingFunction = CAMediaTimingFunction(name: .easeOut)
            fill.add(reveal, forKey: "reveal")
        }
    }
}

enum SidebarTransition {
    static let duration: TimeInterval = 0.13
    static func fadeIn(_ views: [NSView]) {
        for view in views where !view.isHidden {
            view.wantsLayer = true
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            fade.toValue = 1
            fade.duration = duration
            fade.timingFunction = CAMediaTimingFunction(name: .easeOut)
            view.layer?.add(fade, forKey: "sidebarFade")
        }
    }
}

private final class SidebarRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        // Keep the same translucent tint when focus moves into the editor.
        Theme.sidebarSelection.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
}

private final class SidebarOutlineView: NSOutlineView {
    var contextMenu: (() -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        return contextMenu?()
    }
}

private final class SidebarScrollView: NSScrollView {
    var contextMenu: (() -> NSMenu?)?
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu?() }
}

private final class SidebarFileCell: NSTableCellView {
    var labelTrailing: NSLayoutConstraint?
    private var actions: [SidebarIconButton] = []
    var showsActions = false {
        didSet {
            actions.forEach { $0.isHidden = !showsActions }
            labelTrailing?.constant = showsActions ? -54 : -4
        }
    }
    func addActions(target: AnyObject, folderAction: Selector, markdownAction: Selector) {
        for (symbol, label, action) in [("folder.badge.plus", "New Folder", folderAction), ("doc.badge.plus", "New Markdown", markdownAction)] {
            let button = SidebarIconButton()
            SidebarIconButton.configure(button, symbol: symbol, label: label, target: target, action: action)
            button.contentTintColor = Theme.secondary
            button.translatesAutoresizingMaskIntoConstraints = false
            addSubview(button)
            actions.append(button)
            NSLayoutConstraint.activate([
                button.widthAnchor.constraint(equalToConstant: 25), button.heightAnchor.constraint(equalToConstant: 25),
                button.centerYAnchor.constraint(equalTo: centerYAnchor),
                button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: actions.count == 1 ? -27 : -2),
            ])
        }
    }
}

final class SidebarDivider: NSView {
    var onResize: ((CGFloat) -> Void)?
    override var mouseDownCanMoveWindow: Bool { false }
    override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
    // This view is only the resize hit target; the backdrop owns the visible line.
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if next.type == .leftMouseUp { break }
            onResize?(next.locationInWindow.x)
        }
    }
}
