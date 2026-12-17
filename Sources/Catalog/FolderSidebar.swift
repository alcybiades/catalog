import AppKit
import QuartzCore

/// One root folder the sidebar lists: the window's folder, or a
/// workspace whose root is missing (see `WorkspaceGroups.swift`).
struct SidebarRepository: Equatable {
    /// The workspace's id for a missing root; nil for a folder shown.
    let id: UUID?
    let name: String
    let url: URL
    let missing: Bool
}

/// What a missing workspace root's menu asks the window to do.
enum SidebarRepositoryAction { case locate, delete }

/// A workspace whose root can't be found: listed, dimmed, until it is
/// located again or the workspace deleted.
final class MissingRepositoryItem {
    let repository: SidebarRepository
    init(_ repository: SidebarRepository) { self.repository = repository }
}

final class FolderSidebar: NSView, NSOutlineViewDataSource, NSOutlineViewDelegate, ThemeRefreshing {
    var onRefresh: (() -> Void)?
    var onOpen: ((URL) -> Void)?
    var onToggleSidebar: (() -> Void)?
    var onBrowse: (() -> Void)?
    /// The workspace switcher was clicked; it anchors the switcher popover.
    var onSwitcher: ((NSView) -> Void)?
    var onRepositoryAction: ((SidebarRepositoryAction, UUID) -> Void)?
    private let outline = SidebarOutlineView()
    /// The tree, for the drop support in FolderSidebar+Drop.swift.
    var outlineView: NSOutlineView { outline }
    private let scroll = SidebarScrollView()
    private let toggle = SidebarIconButton()
    private let browseButton = SidebarIconButton()
    let switcher = WorkspaceSwitcherButton()
    /// Whether the workspace switcher shows (not while there are no workspaces).
    var showsSwitcher = true { didSet { if showsSwitcher != oldValue { needsLayout = true } } }
    /// The browsed folder's path, in the lower-left corner.
    private let pathIcon = NSImageView()
    private let pathLabel = NSTextField(labelWithString: "")
    /// Names a new or existing row in place (`SidebarRename.swift`).
    private let nameEditor = SidebarNameEditor()
    /// Watcher changes that arrived mid-rename, applied once it ends.
    private var deferredChanges: [Workspace.Change] = []
    /// What follows finished edits (opening a new file), held while another edit runs.
    private var followUps: [() -> Void] = []
    /// Set while `commitNameEdit` ends an edit, so the tree updates at once.
    private var endingNow = false
    /// The last edit's item before and after (a drop's stale row maps to it).
    private var lastRename: (old: URL, new: URL)?
    /// Top-level rows: a `FileNode` per repository found, a
    /// `MissingRepositoryItem` per one that isn't.
    private var items: [AnyObject] = []
    var roots: [FileNode] { items.compactMap { $0 as? FileNode } }
    private var repositories: [ObjectIdentifier: SidebarRepository] = [:]
    private var canonicalRoots: [ObjectIdentifier: String] = [:]
    /// The repository the window works in: bold, and its path in the footer.
    private(set) var activeRoot: URL?
    /// The collapse toggle's x: just past the window buttons.
    var leadingInset = TabBarView.cornerPadding { didSet { needsLayout = true } }
    /// The active repository's folder, else the first listed.
    var rootURL: URL? { activeRoot ?? roots.first?.url }
    /// Repositories listed, in order (scripting and tests).
    var listedRepositories: [SidebarRepository] {
        items.compactMap { ($0 as? MissingRepositoryItem)?.repository ?? repositories[ObjectIdentifier($0)] }
    }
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
        switcher.target = self
        switcher.action = #selector(showSwitcher)
        addSubview(switcher)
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
        outline.setDraggingSourceOperationMask([.copy, .move, .generic], forLocal: true)
        // Files and folders dropped on rows move (or with Option copy) there: FolderSidebar+Drop.swift.
        outline.registerForDraggedTypes([.fileURL])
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
        configureNameEditor()
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        let rowY = bounds.height - TabBarView.cornerPadding - 31
        toggle.frame = NSRect(x: leadingInset, y: rowY, width: 30, height: 31)
        browseButton.frame = NSRect(x: bounds.width - FileBrowser.toggleInset - 30, y: rowY, width: 30, height: 31)
        let controlsHeight = TabBarView.cornerPadding + 31 + 8
        // The workspace switcher sits under the controls, over the tree;
        // hidden (the tree as before workspaces) while there are none.
        let switcherHeight: CGFloat = showsSwitcher ? 30 : -4
        switcher.isHidden = !showsSwitcher
        switcher.frame = NSRect(x: 8, y: bounds.height - controlsHeight - switcherHeight,
                                width: max(0, bounds.width - 20), height: max(0, switcherHeight))
        let footerHeight: CGFloat = 30
        pathIcon.frame = NSRect(x: 14, y: 9, width: 14, height: 13)
        let labelHeight = ceil(pathLabel.intrinsicContentSize.height)
        pathLabel.frame = NSRect(x: 32, y: 15.5 - labelHeight / 2, width: max(0, bounds.width - 46), height: labelHeight)
        // Extra trailing inset keeps rows clear of the resize divider.
        scroll.frame = bounds.width < 16 ? .zero : NSRect(x: 6, y: footerHeight, width: bounds.width - 16,
                                                          height: max(0, bounds.height - controlsHeight - switcherHeight - 4 - footerHeight))
    }
    func fadeInContents() {
        SidebarTransition.fadeIn([browseButton, switcher, scroll, pathIcon, pathLabel])
    }
    func applyTheme() {
        nameEditor.commit()
        refreshControls()
        outline.reloadData()
        updateRootActions()
    }
    private func refreshControls() {
        toggle.contentTintColor = Theme.secondary
        browseButton.contentTintColor = Theme.secondary
        pathIcon.contentTintColor = Theme.secondary
        pathLabel.textColor = Theme.secondary
        [toggle, browseButton, switcher].forEach { $0.needsDisplay = true }
    }
    @objc private func collapse() { onToggleSidebar?() }
    @objc private func browse() { onBrowse?() }
    @objc private func showSwitcher() { onSwitcher?(switcher) }

    /// Lists a single folder (the ~/Documents fallback, or a test's root).
    func setRoot(_ url: URL) {
        setRepositories([SidebarRepository(id: nil, name: url.lastPathComponent, url: url, missing: false)], active: url)
    }

    /// Lists the workspace's repositories, keeping expansion and selection
    /// for those still listed. A repository new to the list opens expanded
    /// when it is the active one.
    func setRepositories(_ list: [SidebarRepository], active: URL?) {
        nameEditor.commit()
        let expanded = Set((0..<outline.numberOfRows).compactMap { row -> String? in
            guard let node = outline.item(atRow: row) as? FileNode, outline.isItemExpanded(node) else { return nil }
            return node.url.standardizedFileURL.path
        })
        let previous = Set(roots.map { $0.url.standardizedFileURL.path })
        let selected = (outline.item(atRow: outline.selectedRow) as? FileNode)?.url
        let reused = Dictionary(roots.map { ($0.url.standardizedFileURL.path, $0) }, uniquingKeysWith: { first, _ in first })
        items = []; repositories = [:]; canonicalRoots = [:]
        for repository in list {
            if repository.missing { items.append(MissingRepositoryItem(repository)); continue }
            let node = reused[repository.url.standardizedFileURL.path] ?? FileNode(repository.url)
            items.append(node)
            repositories[ObjectIdentifier(node)] = repository
            canonicalRoots[ObjectIdentifier(node)] = Workspace.canonicalPath(node.url)
        }
        activeRoot = active?.standardizedFileURL
        updatePathLabel()
        outline.reloadData()
        for root in roots where !previous.contains(root.url.standardizedFileURL.path) && root.url.standardizedFileURL == activeRoot {
            outline.expandItem(root)
        }
        var row = 0
        while row < outline.numberOfRows {
            if let node = outline.item(atRow: row) as? FileNode, expanded.contains(node.url.standardizedFileURL.path) { outline.expandItem(node) }
            row += 1
        }
        if let selected { select(selected) }
        updateRootActions()
    }

    /// Marks the repository the window works in.
    func setActive(_ url: URL?, expand: Bool = false) {
        let url = url?.standardizedFileURL
        if url != activeRoot {
            activeRoot = url
            updatePathLabel()
            for root in roots { reloadCell(root) }
        }
        if expand, let root = roots.first(where: { $0.url.standardizedFileURL == url }) { outline.expandItem(root) }
    }

    private func updatePathLabel() {
        let url = rootURL
        pathLabel.stringValue = url.map { ($0.path as NSString).abbreviatingWithTildeInPath } ?? ""
        pathLabel.toolTip = url?.path
    }
    private func reloadCell(_ item: Any) {
        let row = outline.row(forItem: item)
        guard row >= 0 else { return }
        outline.reloadData(forRowIndexes: IndexSet(integer: row), columnIndexes: IndexSet(integer: 0))
    }
    private func isRoot(_ node: FileNode) -> Bool { roots.contains { $0 === node } }
    /// The repository root a node belongs to.
    private func root(of node: FileNode) -> FileNode? { root(of: node.url) }
    func root(of url: URL) -> FileNode? {
        let path = url.standardizedFileURL.pathComponents
        return roots.filter { path.starts(with: $0.url.standardizedFileURL.pathComponents) }
            .max { $0.url.pathComponents.count < $1.url.pathComponents.count }
    }

    /// The workspace watcher applies filesystem changes as they happen, so
    /// window activation and post-operation nudges have nothing to rescan.
    /// Whether a `Workspace` watches the roots; ~/Documents, browsed
    /// without one, re-lists on activation instead.
    var isWatched = true
    /// Drops (FolderSidebar+Drop.swift): called before files move, so open
    /// notes save first, and after, so their tabs follow.
    var onWillTransfer: (([URL]) -> Void)?
    var onItemsMoved: (([(from: URL, to: URL)]) -> Void)?
    let dropState = SidebarDropState()
    @objc func refresh() {
        guard !isWatched else { return }
        for root in roots { apply(Workspace.Change(root: Workspace.canonicalPath(root.url), directories: nil)) }
    }
    /// Explicit "Refresh Folder": re-list every loaded directory and rescan
    /// anything else showing this workspace.
    @objc private func reloadFolder() {
        let target = (outline.item(atRow: outline.selectedRow) as? FileNode).flatMap { root(of: $0) } ?? roots.first
        guard let target else { return }
        Workspace.Change(root: Workspace.canonicalPath(target.url), directories: nil).post()
        onRefresh?()
    }
    @objc private func workspaceChanged(_ notification: Notification) {
        guard let change = notification.userInfo?["change"] as? Workspace.Change,
              roots.contains(where: { canonicalRoots[ObjectIdentifier($0)] == change.root }) else { return }
        apply(change)
    }
    /// Updates changed directories in place, so expansion, selection and
    /// scroll position survive.
    func apply(_ change: Workspace.Change) {
        // Mid-rename the tree holds still, so the edit and its text survive.
        if nameEditor.isEditing { deferredChanges.append(change); return }
        var stale: [FileNode] = []
        for root in roots where (canonicalRoots[ObjectIdentifier(root)] ?? Workspace.canonicalPath(root.url)) == change.root {
            // Listed children are already canonical; only the root's own
            // spelling may differ (e.g. /var vs /private/var).
            let prefix = root.url.path + "/"
            func path(_ node: FileNode) -> String {
                if node === root { return change.root }
                return node.url.path.hasPrefix(prefix) ? change.root + "/" + node.url.path.dropFirst(prefix.count) : node.url.path
            }
            func visit(_ node: FileNode) {
                guard let loaded = node.loadedChildren else { return }
                if change.affects(path: path(node)) { stale.append(node) }
                loaded.forEach(visit)
            }
            visit(root)
        }
        guard !stale.isEmpty else { return }
        for node in stale {
            guard outline.row(forItem: node) >= 0, outline.isItemExpanded(node) else { node.invalidate(); continue }
            let before = node.children.map(\.url.path)
            node.reloadChildren()
            for step in node.children.map(\.url.path).difference(from: before) {
                switch step {
                case .remove(let offset, _, _): outline.removeItems(at: [offset], inParent: node, withAnimation: [])
                case .insert(let offset, _, _): outline.insertItems(at: [offset], inParent: node, withAnimation: [])
                }
            }
        }
        updateRootActions()
    }
    func refreshFont() {
        nameEditor.commit()
        pathLabel.font = Theme.interfaceFont(size: 10.5)
        switcher.needsDisplay = true
        needsLayout = true
        outline.reloadData()
        updateRootActions()
    }
    var creationDirectory: URL? {
        guard let node = outline.item(atRow: outline.selectedRow) as? FileNode else { return rootURL }
        return node.isDirectory ? node.url : node.url.deletingLastPathComponent()
    }
    override func menu(for event: NSEvent) -> NSMenu? { contextMenu() }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        let selectedItem = outline.item(atRow: outline.selectedRow)
        // A workspace whose root is missing: Locate… or Delete.
        if let missing = (selectedItem as? MissingRepositoryItem)?.repository, let id = missing.id {
            for (title, action) in [("Locate “\(missing.name)”…", SidebarRepositoryAction.locate), ("Delete Workspace…", .delete)] {
                let item = menu.addItem(withTitle: title, action: #selector(repositoryCommand(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = RepositoryCommand(action: action, id: id)
            }
            return menu
        }
        // An image or video: copy it, or quote it into a note.
        if let node = selectedItem as? FileNode, !node.isDirectory {
            let items = ImageClipboard.menuItems(for: node.url)
            items.forEach(menu.addItem)
            if !items.isEmpty { menu.addItem(.separator()) }
        }
        if let directory = creationDirectory {
            for (title, action) in [("New Folder", #selector(newFolder(_:))), ("New File", #selector(newFile(_:)))] {
                let item = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
                item.representedObject = directory
            }
            menu.addItem(.separator())
        }
        if let node = selectedItem as? FileNode, !isRoot(node) {
            let item = menu.addItem(withTitle: "Rename", action: #selector(renameSelected(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = node.url
            menu.addItem(.separator())
        }
        menu.addItem(withTitle: "Refresh Folder", action: #selector(reloadFolder), keyEquivalent: "").target = self
        return menu
    }
    private final class RepositoryCommand {
        let action: SidebarRepositoryAction, id: UUID
        init(action: SidebarRepositoryAction, id: UUID) { self.action = action; self.id = id }
    }
    @objc private func repositoryCommand(_ sender: NSMenuItem) {
        guard let command = sender.representedObject as? RepositoryCommand else { return }
        onRepositoryAction?(command.action, command.id)
    }
    @objc private func newFolder(_ sender: Any?) { newItem(.folder, sender: sender) }
    @objc private func newFile(_ sender: Any?) { newItem(.file, sender: sender) }
    @objc private func newMarkdown(_ sender: Any?) { newItem(.markdown, sender: sender) }

    /// A root row's own creation buttons create in that repository, unless
    /// a folder inside it is selected.
    private func directory(for sender: Any?) -> URL? {
        if let url = (sender as? NSMenuItem)?.representedObject as? URL { return url }
        if let view = sender as? NSView {
            let row = outline.row(for: view)
            if row >= 0, let root = outline.item(atRow: row) as? FileNode, isRoot(root) {
                if let selected = outline.item(atRow: outline.selectedRow) as? FileNode, self.root(of: selected) === root {
                    return creationDirectory
                }
                return root.url
            }
        }
        return creationDirectory
    }

    // MARK: - New items and renaming in place

    private func configureNameEditor() {
        nameEditor.home = outline
        nameEditor.rename = { [weak self] url, name in self?.renameItem(url, to: name) }
        nameEditor.onEnd = { [weak self] old, new, reselect, then in self?.nameEditingEnded(old, new, reselect: reselect, then: then) }
        outline.onReturn = { [weak self] in self?.renameSelected(nil) ?? false }
    }

    /// Creates an untitled item at once (no dialog) in the target folder and
    /// puts its name into editing, as Finder and Xcode do. A new file opens
    /// once its name is settled.
    func newItem(_ kind: WorkspaceItemKind, sender: Any? = nil) {
        nameEditor.commit()
        guard let directory = directory(for: sender) else { return }
        let start = kind == .folder ? SidebarNaming.folderName : kind == .markdown ? SidebarNaming.markdownName : SidebarNaming.fileName
        let name = SidebarNaming.uniqueName(start, isDirectory: kind == .folder) {
            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
        }
        let url: URL
        do { url = try kind.create(named: name, in: directory) } catch { NSSound.beep(); return }
        // Reveal it now rather than after the watcher's report.
        if let root = root(of: directory) {
            apply(Workspace.Change(root: Workspace.canonicalPath(root.url), directories: [Workspace.canonicalPath(directory)]))
        }
        reveal(url, expandingTarget: false)
        let open: ((URL) -> Void)? = kind == .folder ? nil : { [weak self] in self?.onOpen?($0) }
        if !beginRenaming(url, then: open) { open?(url) }
    }

    /// Rename (the row menu) and Return on a selected row. Never a root.
    @discardableResult
    @objc private func renameSelected(_ sender: Any?) -> Bool {
        let url = (sender as? NSMenuItem)?.representedObject as? URL
            ?? (outline.item(atRow: outline.selectedRow) as? FileNode)?.url
        guard let url else { return false }
        return beginRenaming(url)
    }

    private func row(for url: URL) -> Int {
        (0..<outline.numberOfRows).first { (outline.item(atRow: $0) as? FileNode)?.url.standardizedFileURL == url.standardizedFileURL } ?? -1
    }

    @discardableResult
    private func beginRenaming(_ url: URL, then: ((URL) -> Void)? = nil) -> Bool {
        let row = row(for: url)
        guard row >= 0, let node = outline.item(atRow: row) as? FileNode, !isRoot(node) else { return false }
        outline.scrollRowToVisible(row)
        outline.layoutSubtreeIfNeeded()
        guard let field = (outline.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarFileCell)?.textField else { return false }
        return nameEditor.begin(field, url: node.url, isDirectory: node.isDirectory, then: then)
    }

    /// Renames on disk; open tabs follow through the same notification as
    /// the assistant's moves.
    private func renameItem(_ url: URL, to name: String) -> URL? {
        // Spelled as tabs spell it (/var, not a listing's /private/var),
        // while it still exists to be standardized.
        let url = url.standardizedFileURL
        let target = url.deletingLastPathComponent().appendingPathComponent(name)
        onWillTransfer?([url])
        let manager = FileManager.default
        do {
            if name.compare(url.lastPathComponent, options: .caseInsensitive) == .orderedSame {
                // A case-only change, by way of a temporary name.
                let step = url.deletingLastPathComponent().appendingPathComponent(".\(name)-\(UUID().uuidString)")
                try manager.moveItem(at: url, to: step)
                do { try manager.moveItem(at: step, to: target) } catch { try? manager.moveItem(at: step, to: url); throw error }
            } else {
                try manager.moveItem(at: url, to: target)
            }
        } catch { return nil }
        onItemsMoved?([(from: url, to: target)])
        return target
    }

    /// Whether a row's name is being edited (drops hold off spring-loading).
    var isEditingName: Bool { nameEditor.isEditing }

    /// Ends a name edit before a drop (or its undo) changes the tree: the
    /// rename, and the row's move to its sorted place, happen now.
    func commitNameEdit() {
        guard nameEditor.isEditing else { return }
        endingNow = true
        nameEditor.commit()
        endingNow = false
    }

    /// `item` as listed now: the renamed row's node replaces its old one
    /// (a drop resolved on the row whose edit it just committed).
    func currentItem(_ item: Any?) -> Any? {
        guard let node = item as? FileNode, let rename = lastRename,
              node.url.standardizedFileURL == rename.old.standardizedFileURL else { return item }
        let row = row(for: rename.new)
        return row >= 0 ? outline.item(atRow: row) : item
    }

    /// Plays the changes held during the edit, moves a renamed row to its
    /// sorted place (kept expanded and selected), then runs what followed.
    private func nameEditingEnded(_ old: URL, _ new: URL, reselect: Bool, then: ((URL) -> Void)?) {
        let held = deferredChanges
        deferredChanges = []
        lastRename = (old, new)
        let update = { [weak self] in
            guard let self else { return }
            let oldRow = self.row(for: old)
            let wasExpanded = oldRow >= 0 && self.outline.isItemExpanded(self.outline.item(atRow: oldRow))
            let selected = (self.outline.item(atRow: self.outline.selectedRow) as? FileNode)?.url.standardizedFileURL
            held.forEach(self.apply)
            if old.standardizedFileURL != new.standardizedFileURL, let root = self.root(of: new) {
                let parent = new.deletingLastPathComponent()
                self.apply(Workspace.Change(root: Workspace.canonicalPath(root.url), directories: [Workspace.canonicalPath(parent)]))
            }
            // A newer edit (New Folder while naming a note) keeps its row
            // and focus: what follows this one waits for it.
            let editing = self.nameEditor.isEditing
            let row = self.row(for: new)
            if row >= 0, !editing {
                if wasExpanded { self.outline.expandItem(self.outline.item(atRow: row)) }
                if reselect || selected == nil || selected == old.standardizedFileURL {
                    self.outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                    self.outline.scrollRowToVisible(row)
                }
            }
            if let then { self.followUps.append { then(new) } }
            // Opening a file moves focus: never from inside the edit's end.
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.nameEditor.isEditing else { return }
                let followUps = self.followUps
                self.followUps = []
                followUps.forEach { $0() }
            }
        }
        // Before a drop, now; otherwise after the click (or key) that
        // ended the edit has been handled.
        if endingNow { update() } else { DispatchQueue.main.async(execute: update) }
    }

    private func select(_ url: URL) {
        for row in 0..<outline.numberOfRows {
            if (outline.item(atRow: row) as? FileNode)?.url.standardizedFileURL == url.standardizedFileURL {
                outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                return
            }
        }
    }
    /// Expands the tree down to `url` (and `url` itself, unless
    /// `expandingTarget` is false) and selects it.
    func reveal(_ url: URL, expandingTarget: Bool = true) {
        var row = 0
        while row < outline.numberOfRows {
            if let node = outline.item(atRow: row) as? FileNode, node.isDirectory,
               url.standardizedFileURL.path.hasPrefix(node.url.standardizedFileURL.path + "/") || (expandingTarget && url.standardizedFileURL == node.url.standardizedFileURL) {
                outline.expandItem(node)
            }
            row += 1
        }
        select(url)
        outline.scrollRowToVisible(outline.selectedRow)
    }
    private func updateRootActions() {
        for root in roots {
            guard let cell = outline.view(atColumn: 0, row: outline.row(forItem: root), makeIfNecessary: false) as? SidebarFileCell else { continue }
            cell.showsActions = outline.isItemExpanded(root)
        }
    }
    func outlineViewItemDidExpand(_ notification: Notification) {
        updateRootActions()
    }
    func outlineViewItemDidCollapse(_ notification: Notification) { updateRootActions() }
    private func children(_ item: Any?) -> [AnyObject] {
        guard let item else { return items }
        return (item as? FileNode)?.children ?? []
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
        if let missing = item as? MissingRepositoryItem {
            let identifier = NSUserInterfaceItemIdentifier("missing")
            let cell = outlineView.makeView(withIdentifier: identifier, owner: self) as? SidebarFileCell ?? makeCell(identifier, isRoot: false)
            cell.imageView?.image = NSImage(systemSymbolName: "questionmark.folder", accessibilityDescription: "Missing folder")
            cell.imageView?.contentTintColor = Theme.secondary
            cell.textField?.stringValue = missing.repository.name
            cell.textField?.font = Theme.interfaceFont(size: 13.5)
            cell.textField?.textColor = Theme.secondary
            cell.toolTip = "Folder not found: \(missing.repository.url.path). Click to locate it."
            return cell
        }
        guard let node = item as? FileNode else { return nil }
        let isRoot = isRoot(node)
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
        let repository = isRoot ? repositories[ObjectIdentifier(node)] : nil
        cell.textField?.stringValue = repository?.name ?? node.url.lastPathComponent
        let font = Theme.interfaceFont(size: 13.5)
        // With several repositories listed, the active one reads bold.
        let emphasized = isRoot && roots.count > 1 && node.url.standardizedFileURL == activeRoot
        cell.textField?.font = emphasized ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) : font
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
        guard outline.clickedRow >= 0 else { return }
        if let missing = outline.item(atRow: outline.clickedRow) as? MissingRepositoryItem, let id = missing.repository.id {
            onRepositoryAction?(.locate, id); return
        }
        guard let node = outline.item(atRow: outline.clickedRow) as? FileNode else { return }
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
    /// Return on a selected row renames it (Finder); false lets it through.
    var onReturn: (() -> Bool)?
    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if [36, 76].contains(event.keyCode), modifiers.isEmpty, onReturn?() == true { return }
        super.keyDown(with: event)
    }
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
