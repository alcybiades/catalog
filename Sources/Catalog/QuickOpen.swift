import AppKit

/// One file Quick Open offers.
struct QuickOpenResult: Equatable {
    let url: URL
    /// The repository's display name.
    let repository: String
    /// Path within the repository.
    let relativePath: String
}

/// Quick Open (⌘P): finds files by name across the window's current
/// workspace — every repository in it, and nothing outside it — or, in a
/// Local window, in its open folder.
enum QuickOpen {
    static let limit = 50

    /// One repository's files, as its index lists them.
    struct Source {
        let name: String
        let root: URL
        let files: [URL]
    }

    /// Ranks every file of every source: exact name, name prefix, name
    /// contains, then path contains; ties keep repository order, then path.
    static func rank(_ query: String, in sources: [Source], limit: Int = QuickOpen.limit) -> [QuickOpenResult] {
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        var scored: [(score: Int, order: Int, result: QuickOpenResult)] = []
        var order = 0
        for source in sources {
            let rootPath = source.root.standardizedFileURL.path
            let canonicalRoot = Workspace.canonicalPath(source.root)
            for url in source.files {
                let path = url.path
                let relative: String
                if path.hasPrefix(rootPath + "/") { relative = String(path.dropFirst(rootPath.count + 1)) }
                else if path.hasPrefix(canonicalRoot + "/") { relative = String(path.dropFirst(canonicalRoot.count + 1)) }
                else { relative = url.lastPathComponent }
                order += 1
                let score: Int
                if needle.isEmpty { score = 4 } else {
                    let name = url.lastPathComponent.lowercased()
                    let stem = url.deletingPathExtension().lastPathComponent.lowercased()
                    if name == needle || stem == needle { score = 0 }
                    else if name.hasPrefix(needle) { score = 1 }
                    else if name.contains(needle) { score = 2 }
                    else if relative.lowercased().contains(needle) { score = 3 }
                    else { continue }
                }
                scored.append((score, order, QuickOpenResult(url: url, repository: source.name, relativePath: relative)))
            }
        }
        scored.sort { $0.score != $1.score ? $0.score < $1.score : $0.order < $1.order }
        return scored.prefix(limit).map(\.result)
    }
}

/// The Quick Open panel: a search field over a list of matches, floating
/// at the top of the window. Return opens, Escape (or clicking away) closes.
final class QuickOpenPanel: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate, NSWindowDelegate {
    private final class Panel: NSPanel {
        override var canBecomeKey: Bool { true }
    }
    private let panel = Panel(contentRect: NSRect(x: 0, y: 0, width: 520, height: 360),
                              styleMask: [.borderless], backing: .buffered, defer: false)
    let field = NSTextField()
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let background = NSView()
    private(set) var results: [QuickOpenResult] = []
    /// The window's matches for a query.
    var search: ((String) -> [QuickOpenResult])?
    var onOpen: ((URL) -> Void)?
    var isVisible: Bool { panel.isVisible }
    /// Tests and scripting keep the panel open when the window isn't key.
    var staysOpenWhenInactive = AppState.isTesting

    override init() {
        super.init()
        panel.isReleasedWhenClosed = false
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.delegate = self
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.cornerCurve = .continuous
        background.layer?.masksToBounds = true
        background.layer?.borderWidth = 1
        background.frame = panel.contentView!.bounds
        background.autoresizingMask = [.width, .height]
        panel.contentView?.addSubview(background)
        field.placeholderString = "Open a file in this workspace"
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.delegate = self
        field.setAccessibilityLabel("Quick Open")
        background.addSubview(field)
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("result")))
        table.headerView = nil
        table.rowHeight = 36
        table.backgroundColor = .clear
        table.style = .plain
        table.intercellSpacing = .zero
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.action = #selector(openSelected)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.scrollerStyle = .overlay
        background.addSubview(scroll)
    }

    func show(over window: NSWindow, query: String = "") {
        background.layer?.backgroundColor = Theme.background.withAlphaComponent(1).cgColor
        background.layer?.borderColor = Theme.wash.withAlphaComponent(0.12).cgColor
        field.font = Theme.interfaceFont(size: 17)
        field.textColor = Theme.foreground
        let width = min(520, window.frame.width - 40)
        let frame = NSRect(x: window.frame.midX - width / 2, y: window.frame.maxY - 80 - 360, width: width, height: 360)
        panel.setFrame(frame, display: false)
        let bounds = background.bounds
        field.frame = NSRect(x: 16, y: bounds.height - 44, width: bounds.width - 32, height: 26)
        scroll.frame = NSRect(x: 6, y: 6, width: bounds.width - 12, height: bounds.height - 56)
        if panel.parent !== window { panel.parent?.removeChildWindow(panel); window.addChildWindow(panel, ordered: .above) }
        field.stringValue = query
        update()
        // Test instances never take focus.
        if AppState.isTesting { panel.orderFront(nil) } else { panel.makeKeyAndOrderFront(nil) }
        panel.makeFirstResponder(field)
    }

    func dismiss() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
    }

    /// Re-runs the search (as typed, or when the workspace's indexes fill in).
    func update() {
        results = search?(field.stringValue) ?? []
        table.reloadData()
        if !results.isEmpty { table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false) }
    }

    func controlTextDidChange(_ obj: Notification) { update() }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.moveDown(_:)): move(1); return true
        case #selector(NSResponder.moveUp(_:)): move(-1); return true
        case #selector(NSResponder.insertNewline(_:)): openSelected(); return true
        case #selector(NSResponder.cancelOperation(_:)): dismiss(); return true
        default: return false
        }
    }

    private func move(_ delta: Int) {
        guard !results.isEmpty else { return }
        let row = max(0, min(results.count - 1, table.selectedRow + delta))
        table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        table.scrollRowToVisible(row)
    }

    @objc func openSelected() {
        guard results.indices.contains(table.selectedRow) else { return }
        let url = results[table.selectedRow].url
        dismiss()
        onOpen?(url)
    }

    func windowDidResignKey(_ notification: Notification) {
        if !staysOpenWhenInactive { dismiss() }
    }

    func numberOfRows(in tableView: NSTableView) -> Int { max(1, results.count) }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cell = NSView()
        guard results.indices.contains(row) else {
            let empty = NSTextField(labelWithString: "No matching files in this workspace")
            empty.font = Theme.interfaceFont(size: 13)
            empty.textColor = Theme.secondary
            empty.frame = NSRect(x: 12, y: 9, width: 440, height: 18)
            cell.addSubview(empty)
            return cell
        }
        let result = results[row]
        let icon = NSImageView(frame: NSRect(x: 10, y: 10, width: 16, height: 16))
        icon.image = NSImage(systemSymbolName: FileKind.classify(result.url) == .markdown ? "doc.text" : "doc", accessibilityDescription: nil)
        icon.contentTintColor = Theme.secondary
        let name = NSTextField(labelWithString: result.url.lastPathComponent)
        name.font = Theme.interfaceFont(size: 13.5)
        name.textColor = Theme.foreground
        name.lineBreakMode = .byTruncatingMiddle
        let detail = NSTextField(labelWithString: result.repository + " / " + (result.relativePath as NSString).deletingLastPathComponent)
        detail.font = Theme.interfaceFont(size: 11)
        detail.textColor = Theme.secondary
        detail.lineBreakMode = .byTruncatingHead
        let width = max(100, tableView.bounds.width - 46)
        name.frame = NSRect(x: 34, y: 17, width: width, height: 17)
        detail.frame = NSRect(x: 34, y: 2, width: width, height: 15)
        [icon, name, detail].forEach(cell.addSubview)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? { QuickOpenRowView() }
}

private final class QuickOpenRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        Theme.sidebarSelection.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 2, dy: 1), xRadius: 7, yRadius: 7).fill()
    }
}
