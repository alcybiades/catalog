import AppKit

/// What a drop in progress needs between validations.
final class SidebarDropState {
    fileprivate var springNode: FileNode?
    fileprivate var springTimer: Timer?
    /// A scripted drop has no pointer over the row to check.
    fileprivate var springChecksPointer = true
    /// A transfer running off the main thread.
    fileprivate(set) var transferring = false
    /// The last drop's (or undo's) failures, for the test-mode dump.
    fileprivate(set) var lastFailures: [SidebarTransfer.Failure] = []
}

/// Dropping files and folders on the sidebar moves them into the folder
/// under the pointer (Option copies), through `SidebarDrop` and
/// `SidebarTransfer`. Rows dragged within the sidebar take the same path.
/// See docs/sidebar-drop.md.
extension FolderSidebar {
    struct DropResolution {
        let destination: URL
        /// The row that highlights: the destination folder's (nil: the whole list).
        let node: FileNode?
        let sources: [URL]
        let operation: SidebarDropOperation
    }

    /// Where a drop of `urls` proposed on `item` lands, and how, or why not.
    func resolveDrop(urls: [URL], proposedItem item: Any?, allowsMove: Bool, allowsCopy: Bool, allowsGeneric: Bool,
                     optionHeld: Bool) -> Result<DropResolution, SidebarDrop.Refusal> {
        if item is MissingRepositoryItem { return .failure(.notWritable) }
        let proposed = item as? FileNode
        guard let destination = SidebarDrop.destination(proposedItem: proposed?.url, itemIsDirectory: proposed?.isDirectory ?? false,
                                                        root: rootURL) else { return .failure(.nothingToDrop) }
        let node: FileNode?
        if let proposed, proposed.isDirectory { node = proposed }
        else if let proposed { node = outlineView.parent(forItem: proposed) as? FileNode }
        else { node = roots.first { $0.url.standardizedFileURL == destination.standardizedFileURL } }
        guard let operation = SidebarDrop.operation(allowsMove: allowsMove, allowsCopy: allowsCopy,
                                                    allowsGeneric: allowsGeneric, optionHeld: optionHeld) else {
            return .failure(.nothingToDrop)
        }
        return SidebarDrop.validate(sources: urls, destination: destination).map {
            DropResolution(destination: destination, node: node, sources: $0, operation: operation)
        }
    }

    private func droppedURLs(_ info: NSDraggingInfo) -> [URL] {
        info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    private func resolveDrop(_ info: NSDraggingInfo, proposedItem item: Any?) -> Result<DropResolution, SidebarDrop.Refusal> {
        let mask = info.draggingSourceOperationMask
        return resolveDrop(urls: droppedURLs(info), proposedItem: item, allowsMove: mask.contains(.move),
                           allowsCopy: mask.contains(.copy), allowsGeneric: mask.contains(.generic),
                           optionHeld: NSEvent.modifierFlags.contains(.option))
    }

    @objc func outlineView(_ outlineView: NSOutlineView, validateDrop info: NSDraggingInfo, proposedItem item: Any?,
                     proposedChildIndex index: Int) -> NSDragOperation {
        guard case .success(let drop) = resolveDrop(info, proposedItem: item) else {
            cancelSpringLoading()
            return []
        }
        // A file row or a gap highlights the folder it lands in.
        outlineView.setDropItem(drop.node, dropChildIndex: NSOutlineViewDropOnItemIndex)
        if let folder = item as? FileNode, folder.isDirectory, index == NSOutlineViewDropOnItemIndex {
            armSpringLoading(folder)
        } else {
            cancelSpringLoading()
        }
        return drop.operation == .move ? .move : .copy
    }

    @objc func outlineView(_ outlineView: NSOutlineView, acceptDrop info: NSDraggingInfo, item: Any?, childIndex index: Int) -> Bool {
        cancelSpringLoading()
        // A name being edited is committed first (its row may be the target).
        commitNameEdit()
        guard case .success(let drop) = resolveDrop(info, proposedItem: currentItem(item)) else { return false }
        performDrop(drop)
        return true
    }

    // MARK: Spring loading

    /// System Settings' spring-loading delay (Accessibility ▸ Pointer Control), else half a second.
    static var springLoadingDelay: TimeInterval? {
        if (UserDefaults.standard.object(forKey: "com.apple.springing.enabled") as? Bool) == false { return nil }
        let delay = (UserDefaults.standard.object(forKey: "com.apple.springing.delay") as? Double) ?? 0.5
        return min(max(delay, 0.1), 2)
    }

    /// A collapsed folder hovered during a drag opens after a moment, as in Finder.
    fileprivate func armSpringLoading(_ folder: FileNode) {
        guard dropState.springNode !== folder else { return }
        cancelSpringLoading()
        // Rows don't open under a name being edited.
        guard !isEditingName, !outlineView.isItemExpanded(folder), let delay = Self.springLoadingDelay else { return }
        dropState.springNode = folder
        dropState.springTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let folder = self.dropState.springNode else { return }
                self.dropState.springNode = nil
                self.dropState.springTimer = nil
                if self.dropState.springChecksPointer {
                    // Only while the drag is still over that row.
                    guard NSEvent.pressedMouseButtons & 1 != 0, let window = self.window else { return }
                    let point = self.outlineView.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
                    guard self.outlineView.row(at: point) == self.outlineView.row(forItem: folder) else { return }
                }
                self.outlineView.expandItem(folder)
            }
        }
    }

    fileprivate func cancelSpringLoading() {
        dropState.springTimer?.invalidate()
        dropState.springTimer = nil
        dropState.springNode = nil
    }

    // MARK: Transfer

    func performDrop(_ drop: DropResolution, completion: (() -> Void)? = nil) {
        commitNameEdit()
        let steps = SidebarDrop.plan(sources: drop.sources, destination: drop.destination)
        let operation = drop.operation
        onWillTransfer?(steps.map(\.source))
        if SidebarTransfer.isRenameOnly(steps, operation: operation) {
            finishDrop(SidebarTransfer.perform(steps, operation: operation), operation: operation, destination: drop.destination)
            completion?()
            return
        }
        // Copies (and moves across volumes) may take a while.
        dropState.transferring = true
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = SidebarTransfer.perform(steps, operation: operation)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.dropState.transferring = false
                self.finishDrop(outcome, operation: operation, destination: drop.destination)
                completion?()
            }
        }
    }

    private func finishDrop(_ outcome: SidebarTransfer.Outcome, operation: SidebarDropOperation, destination: URL) {
        settle(outcome, operation: operation, moves: outcome.done.map { ($0.source, $0.target) })
        revealTransferred(outcome.done.map(\.target), in: destination)
        if !outcome.done.isEmpty, let undo = window?.undoManager {
            let done = outcome.done
            undo.registerUndo(withTarget: self) { $0.undoTransfer(done, operation: operation) }
            undo.setActionName(operation.actionName)
        }
    }

    /// Puts moved items back (never over something now in their place),
    /// or sends copies to the Trash. Runs synchronously so its redo
    /// registers as a redo.
    private func undoTransfer(_ steps: [SidebarDrop.Step], operation: SidebarDropOperation) {
        commitNameEdit()
        onWillTransfer?(steps.map(\.target))
        let outcome: SidebarTransfer.Outcome
        let undone: [SidebarDrop.Step]
        if operation == .move {
            outcome = SidebarTransfer.perform(SidebarTransfer.reversed(steps), operation: .move)
            undone = SidebarTransfer.reversed(outcome.done)
            settle(outcome, operation: .move, moves: outcome.done.map { ($0.source, $0.target) })
            revealTransferred(outcome.done.map(\.target), in: nil)
        } else {
            // Test runs keep their "Trash" in the run's folder, never the user's.
            outcome = SidebarTransfer.trashCopies(steps, trash: AppState.isTesting ? AppState.supportDirectory.appendingPathComponent("Trash") : nil)
            undone = outcome.done
            settle(outcome, operation: .copy, moves: [], also: outcome.done.map(\.target))
        }
        guard !undone.isEmpty, let undo = window?.undoManager else { return }
        undo.registerUndo(withTarget: self) { $0.redoTransfer(undone, operation: operation) }
        undo.setActionName(operation.actionName)
    }

    private func redoTransfer(_ steps: [SidebarDrop.Step], operation: SidebarDropOperation) {
        commitNameEdit()
        onWillTransfer?(steps.map(\.source))
        let outcome = SidebarTransfer.perform(steps, operation: operation)
        settle(outcome, operation: operation, moves: outcome.done.map { ($0.source, $0.target) })
        revealTransferred(outcome.done.map(\.target), in: nil)
        guard !outcome.done.isEmpty, let undo = window?.undoManager else { return }
        let done = outcome.done
        undo.registerUndo(withTarget: self) { $0.undoTransfer(done, operation: operation) }
        undo.setActionName(operation.actionName)
    }

    /// Updates the tree in place, lets tabs follow moved files, and reports failures.
    private func settle(_ outcome: SidebarTransfer.Outcome, operation: SidebarDropOperation,
                        moves: [(from: URL, to: URL)], also: [URL] = []) {
        dropState.lastFailures = outcome.failures
        var directories: [String: (root: FileNode, paths: Set<String>)] = [:]
        let touched = moves.flatMap { [$0.from, $0.to] } + also
        for url in touched {
            let directory = url.deletingLastPathComponent()
            guard let root = root(of: directory) else { continue }
            let key = Workspace.canonicalPath(root.url)
            directories[key, default: (root, [])].paths.insert(Workspace.canonicalPath(directory))
        }
        for (key, entry) in directories { apply(Workspace.Change(root: key, directories: entry.paths)) }
        if operation == .move && !moves.isEmpty { onItemsMoved?(moves) }
        if !outcome.failures.isEmpty { showTransferFailures(outcome.failures, operation: operation) }
    }

    /// Opens the destination and selects what landed there (the first
    /// item: the sidebar selects one row at a time), scrolled into view.
    func revealTransferred(_ urls: [URL], in destination: URL?) {
        let folders = ([destination].compactMap { $0 } + urls.map { $0.deletingLastPathComponent() })
            .map { $0.standardizedFileURL.path }
        var row = 0
        while row < outlineView.numberOfRows {
            if let node = outlineView.item(atRow: row) as? FileNode, node.isDirectory {
                let path = node.url.standardizedFileURL.path
                if folders.contains(where: { $0 == path || $0.hasPrefix(path + "/") }) { outlineView.expandItem(node) }
            }
            row += 1
        }
        let wanted = Set(urls.map { $0.standardizedFileURL.path })
        let rows = (0..<outlineView.numberOfRows).filter {
            (outlineView.item(atRow: $0) as? FileNode).map { wanted.contains($0.url.standardizedFileURL.path) } ?? false
        }
        guard let first = rows.first else { return }
        outlineView.selectRowIndexes(IndexSet(integer: first), byExtendingSelection: false)
        if let last = rows.last { outlineView.scrollRowToVisible(last) }
        outlineView.scrollRowToVisible(first)
        // So Edit ▸ Undo reaches the window's undo manager (Undo Move).
        window?.makeFirstResponder(outlineView)
    }

    private func showTransferFailures(_ failures: [SidebarTransfer.Failure], operation: SidebarDropOperation) {
        guard let window else { return }
        let verb = operation == .move ? "moved" : "copied"
        let alert = NSAlert()
        alert.alertStyle = .informational
        if failures.count == 1, let failure = failures.first {
            alert.messageText = "“\(failure.name)” couldn’t be \(verb)."
            alert.informativeText = failure.reason
        } else {
            alert.messageText = "\(failures.count) items couldn’t be \(verb)."
            alert.informativeText = failures.map { "“\($0.name)”: \($0.reason)" }.joined(separator: "\n")
        }
        alert.beginSheetModal(for: window)
    }
}

// MARK: - Test mode

/// Test-mode flags that drop files on the sidebar without a pointer, through
/// the same resolution and transfer as a real drop (see docs/sidebar-drop.md):
///
/// - `--sidebar-drop <row path>` drops on that row (a folder, or a file,
///   which lands in its folder; `""` for empty space, the root), after
///   `--sidebar-drop-delay` seconds (default 1.5).
/// - `--sidebar-drop-source <path>` (repeatable) is what is dropped.
/// - `--sidebar-drop-copy` holds Option; `--sidebar-drop-mask copy|move`
///   limits what the source allows (default both).
/// - `--sidebar-expand <folder>` (repeatable) and `--sidebar-scroll <points>`
///   set the tree up first, to check the drop keeps them.
/// - `--sidebar-drop-undo` then chooses Undo, and `--sidebar-drop-redo` Redo.
/// - `--sidebar-dump <file.json>` writes the sidebar (rows, expansion,
///   selection, scroll) and tabs before, after the drop and after each undo
///   step, the validation, whether a hovered collapsed folder spring-loaded,
///   failures and the undo menu's name.
@MainActor
enum SidebarDropScripting {
    static let valueFlags: Set<String> = ["--sidebar-drop", "--sidebar-drop-source", "--sidebar-drop-mask",
                                          "--sidebar-drop-delay", "--sidebar-expand", "--sidebar-scroll", "--sidebar-dump"]

    nonisolated private static func values(_ flag: String, in args: [String]) -> [String] {
        args.indices.dropLast().filter { args[$0] == flag }.map { args[$0 + 1] }
    }

    static func run(_ args: [String], key: @escaping () -> EditorWindowController?) {
        guard AppState.isTesting, let target = values("--sidebar-drop", in: args).first else { return }
        let delay = Double(values("--sidebar-drop-delay", in: args).first ?? "") ?? 1.5
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard let controller = key() else { return }
            Run(args: args, target: target, controller: controller).start()
        }
    }

    @MainActor private final class Run {
        let args: [String], target: String
        let controller: EditorWindowController
        var sidebar: FolderSidebar { controller.sidebar }
        var report: [String: Any] = [:]
        var snapshots: [[String: Any]] = []

        init(args: [String], target: String, controller: EditorWindowController) {
            self.args = args; self.target = target; self.controller = controller
        }

        func after(_ seconds: TimeInterval, _ work: @escaping () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
        }

        func node(for path: String) -> FileNode? {
            let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
            let outline = sidebar.outlineView
            return (0..<outline.numberOfRows).lazy.compactMap { outline.item(atRow: $0) as? FileNode }
                .first { $0.url.standardizedFileURL.path == wanted }
        }

        func start() {
            for path in SidebarDropScripting.values("--sidebar-expand", in: args) {
                if let folder = node(for: path) { sidebar.outlineView.expandItem(folder) }
            }
            if let y = SidebarDropScripting.values("--sidebar-scroll", in: args).first.flatMap(Double.init),
               let clip = sidebar.outlineView.enclosingScrollView?.contentView {
                clip.scroll(to: NSPoint(x: 0, y: y))
                sidebar.outlineView.enclosingScrollView?.reflectScrolledClipView(clip)
            }
            after(0.3) { self.validate() }
        }

        func validate() {
            snapshot("before")
            let mask = SidebarDropScripting.values("--sidebar-drop-mask", in: args).first
            let item: Any? = target.isEmpty ? nil : node(for: target)
            let sources = SidebarDropScripting.values("--sidebar-drop-source", in: args).map { URL(fileURLWithPath: $0) }
            let result = sidebar.resolveDrop(urls: sources, proposedItem: item, allowsMove: mask != "copy",
                                             allowsCopy: mask != "move", allowsGeneric: false,
                                             optionHeld: args.contains("--sidebar-drop-copy"))
            switch result {
            case .failure(let refusal):
                report["validation"] = "refused: \(refusal)"
                finish()
            case .success(let drop):
                report["validation"] = drop.operation.rawValue
                report["destination"] = drop.destination.path
                // Hover on a collapsed folder first, as a drag would.
                if let folder = item as? FileNode, folder.isDirectory, !sidebar.outlineView.isItemExpanded(folder),
                   let springDelay = FolderSidebar.springLoadingDelay {
                    sidebar.dropState.springChecksPointer = false
                    sidebar.armSpringLoading(folder)
                    after(springDelay + 0.4) {
                        self.report["springLoaded"] = self.sidebar.outlineView.isItemExpanded(folder)
                        self.sidebar.dropState.springChecksPointer = true
                        self.perform(drop)
                    }
                } else {
                    perform(drop)
                }
            }
        }

        func perform(_ drop: FolderSidebar.DropResolution) {
            sidebar.performDrop(drop) {
                self.after(0.5) {
                    self.snapshot("drop")
                    self.undoSteps()
                }
            }
        }

        func undoSteps() {
            guard args.contains("--sidebar-drop-undo"), let undo = controller.window?.undoManager else { return finish() }
            report["undoName"] = undo.undoMenuItemTitle
            undo.undo()
            after(0.5) {
                self.snapshot("undo")
                guard self.args.contains("--sidebar-drop-redo") else { return self.finish() }
                self.report["redoName"] = undo.redoMenuItemTitle
                undo.redo()
                self.after(0.5) { self.snapshot("redo"); self.finish() }
            }
        }

        func snapshot(_ label: String) {
            let outline = sidebar.outlineView
            let rows: [String] = (0..<outline.numberOfRows).compactMap { row in
                guard let node = outline.item(atRow: row) as? FileNode else { return nil }
                let marker = node.isDirectory ? (outline.isItemExpanded(node) ? "▾ " : "▸ ") : ""
                return String(repeating: "  ", count: outline.level(forRow: row)) + marker + node.url.lastPathComponent
            }
            let selected = (outline.item(atRow: outline.selectedRow) as? FileNode)?.url.path
            snapshots.append([
                "label": label, "rows": rows, "selected": selected ?? NSNull(),
                "scrollY": outline.enclosingScrollView?.contentView.bounds.origin.y ?? 0,
                "sidebarFocused": controller.window?.firstResponder === outline,
                "tabs": controller.documents.compactMap { $0.url?.path },
                "windowTitle": controller.window?.title ?? "",
                "failures": sidebar.dropState.lastFailures.map { "\($0.name): \($0.reason)" },
            ])
        }

        func finish() {
            report["snapshots"] = snapshots
            guard let path = SidebarDropScripting.values("--sidebar-dump", in: args).first,
                  let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) else { return }
            try? data.write(to: URL(fileURLWithPath: path))
        }
    }
}
