import AppKit

// A window's workspace (a `WorkspaceGroup`: one root directory) and the
// folder it works in (`workspace`, the older per-folder `Workspace` index).
// See docs/workspaces.md.
//
// - Local (`spaceID == nil`, the default): no workspace. The sidebar shows
//   the opened folder (`localFolder`) or ~/Documents, exactly as before
//   workspaces, and that folder is the one agents, links, the @ picker and
//   Quick Open work in.
// - In a workspace, the sidebar shows its root's tree; Quick Open, the @
//   picker and links work in the root. Agents live in the nearest folder
//   above the current tab's file (within the root) that has
//   `agent-memories/`, else in the root (`agentFolder`).
// - Opening a folder or file inside a workspace's root switches the window
//   to that workspace; anything else opens Local (`showFolder`).

extension EditorWindowController {
    private var store: WorkspaceGroupStore { .shared }

    /// The window's workspace, or nil when the window is Local.
    var space: WorkspaceGroup? { store.workspace(spaceID) }

    /// The folder the window searches and works in: its workspace's root
    /// found on disk, or a Local window's open folder.
    var searchRoots: [(name: String, url: URL)] {
        guard spaceID != nil else { return localFolder.map { [($0.lastPathComponent, $0)] } ?? [] }
        return spaceRoot.map { [($0.lastPathComponent, $0)] } ?? []
    }

    /// Where agents, their memory, chats and permissions live for this
    /// window: in a workspace, the nearest folder holding the current tab's
    /// file (up to the root) that has `agent-memories/`, else the root;
    /// Local, the open folder.
    var agentFolder: URL? {
        guard spaceID != nil, let root = spaceRoot, let active = workspace?.root,
              active.standardizedFileURL == root.standardizedFileURL else { return workspace?.root }
        guard let file = currentDocument.url?.standardizedFileURL,
              file.pathComponents.starts(with: root.standardizedFileURL.pathComponents) else { return root }
        let manager = FileManager.default
        var folder = file.deletingLastPathComponent()
        while folder.pathComponents.count > root.standardizedFileURL.pathComponents.count {
            var isDirectory: ObjCBool = false
            if manager.fileExists(atPath: folder.appendingPathComponent(AgentRoster.folderName).path, isDirectory: &isDirectory),
               isDirectory.boolValue { return folder }
            folder = folder.deletingLastPathComponent()
        }
        return root
    }

    func configureWorkspaces() {
        sidebar.onSwitcher = { [weak self] anchor in self?.showWorkspaceSwitcher(from: anchor) }
        sidebar.onRepositoryAction = { [weak self] action, _ in self?.performRootAction(action) }
        NotificationCenter.default.addObserver(self, selector: #selector(workspaceGroupsChanged),
                                               name: WorkspaceGroupStore.didChange, object: nil)
        reloadRepositories()
    }

    @objc private func workspaceGroupsChanged() {
        // The window's workspace was deleted: the window goes Local, on the
        // folder it was working in.
        if spaceID != nil, space == nil {
            if let folder = workspace?.root { localFolder = folder }
            switchWorkspace(to: nil)
            return
        }
        reloadRepositories()
    }

    // MARK: The sidebar

    /// Re-reads the window's workspace root into the sidebar (finding a
    /// moved one, marking a missing one); a Local window lists its folder
    /// (or ~/Documents).
    func reloadRepositories() {
        let space = self.space
        spaceRoot = space.flatMap(store.resolve)
        let roots = searchRoots.map(\.url)
        let paths = Set(roots.map { $0.standardizedFileURL.path })
        // Indexes of folders no longer shown go.
        repositoryIndexes = repositoryIndexes.filter { paths.contains($0.key) }
        if let active = workspace?.root.standardizedFileURL.path, !paths.contains(active) {
            activateRepository(roots.first)
        }
        sidebar.switcher.show(space)
        // With no workspaces at all, the sidebar is exactly as before them.
        sidebar.showsSwitcher = space != nil || !store.workspaces.isEmpty
        if let space, spaceRoot == nil {
            // The root can't be found: the workspace, dimmed, with Locate… and Delete.
            sidebar.isWatched = false
            sidebar.setRepositories([SidebarRepository(id: space.id, name: space.name, url: space.rootURL, missing: true)], active: nil)
        } else if let folder = roots.first {
            sidebar.isWatched = true
            sidebar.setRoot(folder)
        } else {
            // No folder open: browse ~/Documents, as before workspaces.
            sidebar.isWatched = false
            sidebar.setRoot(AgentSession.defaultDirectory)
        }
        if !browsing, workspace == nil { browser.setRoot(roots.first ?? AgentSession.defaultDirectory) }
        loadedQuickOpenPanel?.update()
    }

    /// The window's folder (its workspace's root, or its Local folder) when
    /// it contains `url`.
    func repositoryRoot(containing url: URL) -> URL? {
        let parts = url.standardizedFileURL.pathComponents
        return searchRoots.map(\.url).first { parts.starts(with: $0.standardizedFileURL.pathComponents) }
    }

    /// The file index of a folder, made on first use.
    func repositoryIndex(_ url: URL) -> Workspace {
        let path = url.standardizedFileURL.path
        if let index = repositoryIndexes[path] { return index }
        let index = Workspace(root: url)
        // Wiki links resolve against the active index, which fills in
        // asynchronously; Quick Open follows it too.
        index.onIndexChanged = { [weak self] in
            guard let self else { return }
            if self.workspace?.root.standardizedFileURL.path == path { self.textView.rehighlight() }
            if self.loadedQuickOpenPanel?.isVisible == true { self.loadedQuickOpenPanel?.update() }
        }
        repositoryIndexes[path] = index
        return index
    }

    /// Makes `url` (the root, or the Local folder) the one the window works
    /// in, or none: agents, links and the @ picker follow it.
    func activateRepository(_ url: URL?, expand: Bool = false) {
        let url = url?.standardizedFileURL
        if workspace?.root.standardizedFileURL != url {
            textView.dismissReferences()
            workspace = url.map(repositoryIndex)
        }
        textView.referencesEnabled = workspace != nil
        sidebar.setActive(url, expand: expand)
        if !browsing {
            browser.isWatched = url != nil
            browser.setRoot(url ?? sidebar.rootURL ?? AgentSession.defaultDirectory)
        }
        updateAgentContext()
        app?.sessionChanged()
    }

    /// Opening a folder (Open Folder…, a drop, the command line, Open
    /// Recent, a restored session). It never makes a workspace:
    /// - inside a workspace's root (the root itself or any folder in it),
    ///   the window switches to that workspace and reveals the folder;
    /// - otherwise the window opens it Local, in place (switching to Local
    ///   if it showed a workspace; tabs stay).
    func showFolder(_ url: URL, expand: Bool) {
        let url = url.standardizedFileURL
        if let holder = store.workspace(containing: url) {
            if spaceID != holder.id { switchWorkspace(to: holder.id) } else { reloadRepositories() }
            if let root = spaceRoot {
                activateRepository(root, expand: expand)
                if url.standardizedFileURL != root.standardizedFileURL { sidebar.reveal(url) }
            }
            return
        }
        localFolder = url
        // Switching to Local works in its folder, now `url`.
        if spaceID != nil { switchWorkspace(to: nil); return }
        reloadRepositories()
        activateRepository(url, expand: expand)
    }

    /// Opening a file inside a workspace's root switches the window to that
    /// workspace; any other file opens as before (single-file mode, or in
    /// the Local folder).
    func switchToWorkspace(holding url: URL) {
        guard let holder = store.workspace(containing: url), holder.id != spaceID else { return }
        switchWorkspace(to: holder.id)
    }

    /// Local: follows the current tab into the Local folder once per tab
    /// change (so Close Folder sticks until the user moves on).
    func followCurrentDocument() {
        let id = ObjectIdentifier(currentDocument)
        guard followedDocument != id else { return }
        followedDocument = id
        guard let url = currentDocument.url, let root = repositoryRoot(containing: url),
              root.standardizedFileURL != workspace?.root.standardizedFileURL else { return }
        activateRepository(root)
    }

    // MARK: Switching workspaces

    private func setSpace(_ id: UUID?) {
        spaceID = id
        store.setCurrent(id)
    }

    /// Shows another workspace in this window (its root), or Local when
    /// `id` is nil (its folder). Tabs stay open. The choice is where new
    /// windows open.
    func switchWorkspace(to id: UUID?) {
        guard id == nil || store.workspace(id) != nil else { return }
        workspacePopover?.performClose(nil)
        loadedQuickOpenPanel?.dismiss()
        if browsing { setBrowsing(false, animated: false) }
        setSpace(id)
        workspace = nil
        reloadRepositories()
        activateRepository(searchRoots.first?.url, expand: true)
        refreshChrome()
    }

    @objc func switchWorkspace(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID else { return }
        switchWorkspace(to: id)
    }

    @objc func switchToLocal(_ sender: Any?) { switchWorkspace(to: nil) }

    /// Go ▸ Workspace: checks the window's own entry; Edit Workspace… needs
    /// a workspace.
    func validateWorkspaceItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(switchWorkspace(_:)):
            item.state = (item.representedObject as? UUID) == spaceID ? .on : .off
            return true
        case #selector(switchToLocal(_:)):
            item.state = spaceID == nil ? .on : .off
            return true
        default:
            return space != nil
        }
    }

    /// The tab's file sits in another workspace's root (and not in this
    /// window's folder): agents here must not see it. With no workspaces at
    /// all this never applies, as before workspaces.
    func isFromAnotherWorkspace(_ url: URL?) -> Bool {
        guard let url, repositoryRoot(containing: url) == nil, space?.contains(url) != true else { return false }
        return store.workspace(containing: url).map { $0.id != spaceID } ?? false
    }

    // MARK: Agents

    /// The context line telling agents about this window's workspace: its
    /// name and root. Nothing about others, and nothing in a Local window.
    func agentWorkspaceSummary() -> String? {
        guard let space else { return nil }
        let root = spaceRoot ?? space.rootURL
        var line = "Workspace: \(space.name) (the user's workspace in this window; its root folder is \(root.path); work inside it unless asked)"
        if spaceRoot == nil { line += " (the folder is missing)" }
        return line
    }

    // MARK: Quick Open and the @ picker

    /// Files matching `query` in the workspace's root, or in a Local
    /// window's folder.
    func quickOpenResults(_ query: String) -> [QuickOpenResult] {
        QuickOpen.rank(query, in: searchRoots.map { entry in
            QuickOpen.Source(name: entry.name, root: entry.url, files: repositoryIndex(entry.url).files)
        })
    }

    @objc func quickOpen(_ sender: Any?) { showQuickOpen() }

    /// The window's Quick Open panel, made on first use.
    var quickOpenPanel: QuickOpenPanel {
        if let loadedQuickOpenPanel { return loadedQuickOpenPanel }
        let panel = QuickOpenPanel()
        panel.search = { [weak self] query in self?.quickOpenResults(query) ?? [] }
        panel.onOpen = { [weak self] url in self?.openInCurrentTab(url) }
        loadedQuickOpenPanel = panel
        return panel
    }

    func showQuickOpen(query: String = "") {
        guard let window else { return }
        quickOpenPanel.show(over: window, query: query)
    }

    /// The @ picker: the window's folder's files by relative path.
    func referenceCandidates(_ query: String) -> [(URL, String)] {
        guard let workspace else { return [] }
        return workspace.matches(query).map { ($0, FileReference.relativePath(to: $0, from: workspace.root)) }
    }

    // MARK: The switcher

    func showWorkspaceSwitcher(from anchor: NSView) {
        if let workspacePopover, workspacePopover.isShown { workspacePopover.performClose(nil); return }
        let actions = WorkspaceSwitcherActions(
            choose: { [weak self] id in self?.switchWorkspace(to: id) },
            chooseLocal: { [weak self] in self?.switchWorkspace(to: nil) },
            create: { [weak self] in self?.workspacePopover?.performClose(nil); self?.newWorkspace(nil) },
            edit: { [weak self] id in self?.workspacePopover?.performClose(nil); self?.presentWorkspaceEditor(id) },
            move: { [weak self] id, index in
                self?.store.moveWorkspace(id, to: index)
                self?.workspacePopover?.performClose(nil)
            },
            delete: { [weak self] id in self?.workspacePopover?.performClose(nil); self?.confirmDeleteWorkspace(id) },
            cloud: CloudStore.shared.configuration == nil ? nil : { [weak self] in self?.workspacePopover?.performClose(nil); CloudWindow.show() })
        let menu = WorkspaceSwitcherMenu(workspaces: store.workspaces, current: spaceID,
                                         localFolder: localFolder?.lastPathComponent, actions: actions)
        workspacePopover = AgentSheets.popover(menu, relativeTo: anchor.bounds, of: anchor, edge: anchor.isFlipped ? .maxY : .minY)
    }

    /// New Workspace…: choose (or create, with New Folder) the directory
    /// that will be the workspace's root, then name it (the folder's name
    /// by default), and pick an icon and colour.
    @objc func newWorkspace(_ sender: Any?) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose"
        panel.message = "Choose or create the folder for the new workspace. Everything in it belongs to the workspace."
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            if let error = self.store.validateRoot(url) { self.showRootError(error); return }
            // After the open panel's sheet has gone.
            DispatchQueue.main.async { self.presentWorkspaceEditor(nil, root: url) }
        }
    }

    @objc func editWorkspace(_ sender: Any?) {
        // Local has nothing to edit.
        guard let spaceID else { NSSound.beep(); return }
        presentWorkspaceEditor(spaceID)
    }

    func showRootError(_ error: WorkspaceRootError) {
        let alert = NSAlert()
        alert.messageText = "Can't make a workspace of this folder"
        alert.informativeText = error.message
        alert.addButton(withTitle: "OK")
        if let window { alert.beginSheetModal(for: window) } else { alert.runModal() }
    }

    /// The editor sheet for `id`, or for a new workspace at `root` when nil.
    func presentWorkspaceEditor(_ id: UUID?, root: URL? = nil) {
        guard let window else { return }
        let existing = id.flatMap(store.workspace)
        guard existing != nil || root != nil else { return }
        AgentSheets.present(on: window) { [weak self] dismiss in
            WorkspaceEditorSheet(
                title: existing == nil ? "New Workspace" : "Edit Workspace",
                folder: (existing?.rootURL ?? root ?? URL(fileURLWithPath: "/")).path,
                name: existing?.name ?? root?.lastPathComponent ?? "", symbol: existing?.symbol ?? "star", color: existing?.color ?? "purple",
                save: { name, symbol, color in
                    dismiss()
                    guard let self else { return }
                    if let existing {
                        self.store.renameWorkspace(existing.id, to: name)
                        self.store.setAppearance(existing.id, symbol: symbol, color: color)
                    } else if let root {
                        switch self.store.addWorkspace(root: root, name: name, symbol: symbol, color: color) {
                        case .success(let created): self.switchWorkspace(to: created.id)
                        case .failure(let error): self.showRootError(error)
                        }
                    }
                },
                delete: existing.map { existing in { dismiss(); self?.confirmDeleteWorkspace(existing.id) } },
                cancel: dismiss)
        }
    }

    func confirmDeleteWorkspace(_ id: UUID) {
        guard let window, let group = store.workspace(id) else { NSSound.beep(); return }
        let alert = NSAlert()
        alert.messageText = "Delete the workspace “\(group.name)”?"
        alert.informativeText = "Catalog forgets the workspace, and windows showing it go Local. Its folder, files, agents and chats stay where they are."
            + (group.cloud == nil ? "" : " It stops syncing on this Mac, and stays in Catalog Cloud.")
        alert.addButton(withTitle: "Delete Workspace")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.store.removeWorkspace(id)
        }
    }

    /// The missing root's row: Locate… or Delete.
    private func performRootAction(_ action: SidebarRepositoryAction) {
        guard let space else { return }
        switch action {
        case .delete:
            confirmDeleteWorkspace(space.id)
        case .locate:
            let panel = NSOpenPanel()
            panel.canChooseFiles = false; panel.canChooseDirectories = true
            panel.message = "Where is the folder of “\(space.name)” now? It was at \(space.root)."
            panel.prompt = "Locate"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            if let error = store.relocateWorkspace(space.id, to: url) { showRootError(error); return }
            reloadRepositories()
            activateRepository(spaceRoot, expand: true)
        }
    }
}

extension AgentContext {
    /// Scopes a turn for an agent living in `folder`: when that folder isn't
    /// in the window's workspace, the agent sees neither the workspace nor a
    /// tab whose file belongs to a workspace the agent's folder isn't in.
    mutating func scope(toRepository folder: URL) {
        let parts = folder.standardizedFileURL.pathComponents
        func inside(_ url: URL) -> Bool { url.standardizedFileURL.pathComponents.starts(with: parts) }
        if !workspaceRepositories.contains(where: { parts.starts(with: $0.standardizedFileURL.pathComponents) }) {
            workspaceSummary = nil
            workspaceRepositories = []
        }
        guard let fileURL, !inside(fileURL) else { return }
        let store = WorkspaceGroupStore.shared
        if let fileWorkspace = store.workspace(containing: fileURL), store.workspace(containing: folder)?.id != fileWorkspace.id {
            self = AgentContext(kind: .other, title: "a tab from another workspace", workingDirectory: workingDirectory)
        }
    }
}
