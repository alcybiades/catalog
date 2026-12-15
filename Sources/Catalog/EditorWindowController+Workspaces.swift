import AppKit

// A window's workspace (a `WorkspaceGroup`) and the repository it works in
// (`workspace`, the older per-folder `Workspace` index). See docs/workspaces.md.
//
// - Local (`spaceID == nil`, the default): no workspace. The sidebar shows
//   the opened folder (`localFolder`) or ~/Documents, exactly as before
//   workspaces, and that folder is the one agents, links, the @ picker and
//   Quick Open work in.
// - In a workspace, the sidebar lists its repositories, each expandable to
//   its tree. The active repository is the one the current tab's file is
//   in, else the one last opened or expanded. Agents, chats, links and the
//   @ picker key on it exactly as they did on "the open folder".
// - Quick Open and the @ picker reach every repository of the workspace,
//   never another workspace's.
// - Opening a folder never adds it to a workspace (`showFolder`).

extension EditorWindowController {
    private var store: WorkspaceGroupStore { .shared }

    /// The window's workspace, or nil when the window is Local.
    var space: WorkspaceGroup? { store.workspace(spaceID) }

    /// The folders the window searches and works in: its workspace's
    /// repositories found on disk, or a Local window's open folder.
    var searchRoots: [(name: String, url: URL)] {
        guard spaceID != nil else { return localFolder.map { [($0.lastPathComponent, $0)] } ?? [] }
        return resolvedRepositories.map { ($0.repository.displayName, $0.url) }
    }

    func configureWorkspaces() {
        sidebar.onSwitcher = { [weak self] anchor in self?.showWorkspaceSwitcher(from: anchor) }
        sidebar.onExpandRepository = { [weak self] url in self?.repositoryExpanded(url) }
        sidebar.onRepositoryAction = { [weak self] action, id in self?.performRepositoryAction(action, id) }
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

    // MARK: Repositories

    /// Re-reads the workspace's repositories into the sidebar, finding
    /// moved folders and marking missing ones; a Local window lists its
    /// folder (or ~/Documents).
    func reloadRepositories() {
        let space = self.space
        var resolved: [(repository: Repository, url: URL)] = []
        var list: [SidebarRepository] = []
        for repository in space?.repositories ?? [] {
            let url = store.resolve(repository)
            if let url { resolved.append((repository, url)) }
            list.append(SidebarRepository(id: repository.id, name: repository.displayName,
                                          url: url ?? repository.url, missing: url == nil))
        }
        resolvedRepositories = resolved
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
        if space == nil, let localFolder {
            sidebar.isWatched = true
            sidebar.setRoot(localFolder)
        } else if list.isEmpty {
            // No folder (or a workspace without repositories): browse
            // ~/Documents, as before workspaces.
            sidebar.isWatched = false
            sidebar.setRoot(AgentSession.defaultDirectory)
        } else {
            sidebar.isWatched = true
            sidebar.setRepositories(list, active: workspace?.root)
        }
        if !browsing, workspace == nil { browser.setRoot(roots.first ?? AgentSession.defaultDirectory) }
        loadedQuickOpenPanel?.update()
    }

    /// The repository folder (or a Local window's folder) containing `url`
    /// (when they nest: the active one if it contains it, else the deepest).
    func repositoryRoot(containing url: URL) -> URL? {
        let parts = url.standardizedFileURL.pathComponents
        let roots = searchRoots.map(\.url)
        if let active = workspace?.root, parts.starts(with: active.standardizedFileURL.pathComponents),
           roots.contains(where: { $0.standardizedFileURL == active.standardizedFileURL }) {
            return active
        }
        return roots
            .filter { parts.starts(with: $0.standardizedFileURL.pathComponents) }
            .max { $0.pathComponents.count < $1.pathComponents.count }
    }

    /// The file index of a repository, made on first use.
    func repositoryIndex(_ url: URL) -> Workspace {
        let path = url.standardizedFileURL.path
        if let index = repositoryIndexes[path] { return index }
        let index = Workspace(root: url)
        // Wiki links resolve against the active index, which fills in
        // asynchronously; Quick Open follows every index.
        index.onIndexChanged = { [weak self] in
            guard let self else { return }
            if self.workspace?.root.standardizedFileURL.path == path { self.textView.rehighlight() }
            if self.loadedQuickOpenPanel?.isVisible == true { self.loadedQuickOpenPanel?.update() }
        }
        repositoryIndexes[path] = index
        return index
    }

    /// Makes `url` (a repository folder) the one the window works in, or
    /// none: agents, links and the @ picker follow it.
    func activateRepository(_ url: URL?, expand: Bool = false) {
        let url = url?.standardizedFileURL
        if workspace?.root.standardizedFileURL != url {
            textView.dismissReferences()
            workspace = url.map(repositoryIndex)
        }
        textView.referencesEnabled = workspace != nil
        if let url, let spaceID { activeRepositoryBySpace[spaceID] = url }
        sidebar.setActive(url, expand: expand)
        if !browsing {
            browser.isWatched = url != nil
            browser.setRoot(url ?? sidebar.rootURL ?? AgentSession.defaultDirectory)
        }
        updateAgentContext()
        app?.sessionChanged()
    }

    /// Opening a folder (Open Folder…, a drop, the command line, Open
    /// Recent, a restored session). It never joins a workspace (only Add
    /// Repository… does that):
    /// - a window showing a workspace that holds it as a repository works
    ///   in that repository;
    /// - otherwise the window opens it Local, in place (switching to Local
    ///   if it showed a workspace; tabs stay), as Open Folder did before
    ///   workspaces.
    func showFolder(_ url: URL, expand: Bool) {
        let url = url.standardizedFileURL
        if let space, space.repositories.contains(where: { $0.url.standardizedFileURL.path == url.path }) {
            reloadRepositories()
            activateRepository(url, expand: expand)
            return
        }
        localFolder = url
        // Switching to Local works in its folder, now `url`.
        if spaceID != nil { switchWorkspace(to: nil); return }
        reloadRepositories()
        activateRepository(url, expand: expand)
    }

    /// Follows the current tab into its repository, once per tab change
    /// (so Close Folder sticks until the user moves on).
    func followCurrentDocument() {
        let id = ObjectIdentifier(currentDocument)
        guard followedDocument != id else { return }
        followedDocument = id
        guard let url = currentDocument.url, let root = repositoryRoot(containing: url),
              root.standardizedFileURL != workspace?.root.standardizedFileURL else { return }
        activateRepository(root)
    }

    /// An expanded repository is watched; it becomes the active one unless
    /// the current tab already ties the window to another.
    private func repositoryExpanded(_ url: URL) {
        _ = repositoryIndex(url)
        guard url.standardizedFileURL != workspace?.root.standardizedFileURL,
              currentDocument.url.flatMap(repositoryRoot(containing:)) == nil else { return }
        activateRepository(url)
    }

    // MARK: Switching workspaces

    private func setSpace(_ id: UUID?) {
        if let active = workspace?.root, let spaceID { activeRepositoryBySpace[spaceID] = active }
        spaceID = id
        store.setCurrent(id)
    }

    /// Shows another workspace in this window, or Local when `id` is nil:
    /// its repositories in the sidebar, working in the repository last used
    /// there (or the current tab's, or the first); Local works in its
    /// folder. Tabs stay open. The choice is where new windows open.
    func switchWorkspace(to id: UUID?) {
        guard id == nil || store.workspace(id) != nil else { return }
        workspacePopover?.performClose(nil)
        loadedQuickOpenPanel?.dismiss()
        if browsing { setBrowsing(false, animated: false) }
        setSpace(id)
        workspace = nil
        reloadRepositories()
        let paths = searchRoots.map(\.url)
        let remembered = id.flatMap { activeRepositoryBySpace[$0] }.flatMap { url in paths.first { $0.standardizedFileURL == url.standardizedFileURL } }
        let fromTab = currentDocument.url.flatMap(repositoryRoot(containing:))
        activateRepository(fromTab ?? remembered ?? paths.first, expand: true)
        refreshChrome()
    }

    @objc func switchWorkspace(_ sender: Any?) {
        guard let id = (sender as? NSMenuItem)?.representedObject as? UUID else { return }
        switchWorkspace(to: id)
    }

    @objc func switchToLocal(_ sender: Any?) { switchWorkspace(to: nil) }

    /// Go ▸ Workspace: checks the window's own entry; Edit Workspace… and
    /// Add Repository… need a workspace.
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

    /// The tab's file sits in a workspace's repository (and in none of this
    /// window's, nor its Local folder): agents here must not see it. With no
    /// workspaces at all this never applies, as before workspaces.
    func isFromAnotherWorkspace(_ url: URL?) -> Bool {
        guard let url, repositoryRoot(containing: url) == nil, space?.repository(containing: url) == nil else { return false }
        return store.workspaces.contains { $0.id != spaceID && $0.repository(containing: url) != nil }
    }

    // MARK: Agents

    /// The context line telling agents about this workspace: its name and
    /// repositories (paths), the active one marked. Nothing about others,
    /// and nothing at all in a Local window.
    func agentWorkspaceSummary() -> String? {
        guard let space, !space.repositories.isEmpty else { return nil }
        var lines = ["Workspace: \(space.name) (the user's workspace in this window; its repositories are folders, listed below; work in the current one unless asked)"]
        for repository in space.repositories {
            let url = resolvedRepositories.first { $0.repository.id == repository.id }?.url
            var line = "- Repository \(repository.displayName): \((url ?? repository.url).path)"
            if let url, url.standardizedFileURL == workspace?.root.standardizedFileURL { line += " (current)" }
            if url == nil { line += " (missing)" }
            lines.append(line)
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Quick Open and the @ picker

    /// Files matching `query` across the workspace's repositories, or in a
    /// Local window's folder.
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

    /// The @ picker: the active repository's files by relative path, then
    /// the workspace's other repositories', prefixed with their names.
    func referenceCandidates(_ query: String) -> [(URL, String)] {
        guard let workspace else { return [] }
        let limit = 80
        var result = workspace.matches(query).map { ($0, FileReference.relativePath(to: $0, from: workspace.root)) }
        for entry in searchRoots where result.count < limit
            && entry.url.standardizedFileURL != workspace.root.standardizedFileURL {
            let index = repositoryIndex(entry.url)
            result += index.matches(query).prefix(limit - result.count).map {
                ($0, entry.name + "/" + FileReference.relativePath(to: $0, from: entry.url))
            }
        }
        return result
    }

    // MARK: The switcher

    func showWorkspaceSwitcher(from anchor: NSView) {
        if let workspacePopover, workspacePopover.isShown { workspacePopover.performClose(nil); return }
        let actions = WorkspaceSwitcherActions(
            choose: { [weak self] id in self?.switchWorkspace(to: id) },
            chooseLocal: { [weak self] in self?.switchWorkspace(to: nil) },
            create: { [weak self] in self?.workspacePopover?.performClose(nil); self?.newWorkspace(nil) },
            edit: { [weak self] id in self?.workspacePopover?.performClose(nil); self?.presentWorkspaceEditor(id) },
            addRepository: { [weak self] in self?.workspacePopover?.performClose(nil); self?.addRepository(nil) },
            move: { [weak self] id, index in
                self?.store.moveWorkspace(id, to: index)
                self?.workspacePopover?.performClose(nil)
            },
            delete: { [weak self] id in self?.workspacePopover?.performClose(nil); self?.confirmDeleteWorkspace(id) })
        let menu = WorkspaceSwitcherMenu(workspaces: store.workspaces, current: spaceID,
                                         localFolder: localFolder?.lastPathComponent, actions: actions)
        workspacePopover = AgentSheets.popover(menu, relativeTo: anchor.bounds, of: anchor, edge: anchor.isFlipped ? .maxY : .minY)
    }

    @objc func newWorkspace(_ sender: Any?) { presentWorkspaceEditor(nil) }
    @objc func editWorkspace(_ sender: Any?) {
        // Local has nothing to edit.
        guard let spaceID else { NSSound.beep(); return }
        presentWorkspaceEditor(spaceID)
    }

    /// The editor sheet for `id`, or for a new workspace when nil.
    func presentWorkspaceEditor(_ id: UUID?) {
        guard let window else { return }
        let existing = id.flatMap(store.workspace)
        AgentSheets.present(on: window) { [weak self] dismiss in
            WorkspaceEditorSheet(
                title: existing == nil ? "New Workspace" : "Edit Workspace",
                canDelete: existing != nil,
                name: existing?.name ?? "", symbol: existing?.symbol ?? "star", color: existing?.color ?? "purple",
                save: { name, symbol, color in
                    dismiss()
                    guard let self else { return }
                    if let existing {
                        self.store.renameWorkspace(existing.id, to: name)
                        self.store.setAppearance(existing.id, symbol: symbol, color: color)
                    } else {
                        let created = self.store.addWorkspace(name: name, symbol: symbol, color: color)
                        self.switchWorkspace(to: created.id)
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
        alert.informativeText = "Its repositories leave Catalog's list, and windows showing it go Local. Their folders, files, agents and chats stay where they are."
        alert.addButton(withTitle: "Delete Workspace")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [weak self] response in
            guard response == .alertFirstButtonReturn else { return }
            self?.store.removeWorkspace(id)
        }
    }

    /// Adds folders to the window's workspace as repositories: the only way
    /// a folder joins one. A Local window has no workspace to add to.
    @objc func addRepository(_ sender: Any?) {
        guard let space, let spaceID else { NSSound.beep(); return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Add to \(space.name)"
        panel.message = "Choose folders to add to the workspace “\(space.name)”."
        guard panel.runModal() == .OK else { return }
        for url in panel.urls { store.addRepository(url, to: spaceID) }
        reloadRepositories()
        if let last = panel.urls.last { activateRepository(last, expand: true) }
        if sidebarCollapsed { sidebar.onToggleSidebar?() }
    }

    private func performRepositoryAction(_ action: SidebarRepositoryAction, _ id: UUID) {
        guard let space else { return }
        guard let index = space.repositories.firstIndex(where: { $0.id == id }) else { return }
        let repository = space.repositories[index]
        switch action {
        case .moveUp: store.moveRepository(id, in: space.id, to: index - 1)
        case .moveDown: store.moveRepository(id, in: space.id, to: index + 1)
        case .reveal:
            if let url = store.resolve(repository) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        case .rename:
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "Rename Repository"
            alert.informativeText = "The name Catalog shows for \(repository.url.lastPathComponent). The folder keeps its own name; leave this empty to use it."
            alert.addButton(withTitle: "Rename")
            alert.addButton(withTitle: "Cancel")
            let field = NSTextField(string: repository.customName ?? "")
            field.placeholderString = repository.url.lastPathComponent
            field.frame = NSRect(x: 0, y: 0, width: 300, height: 24)
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.store.renameRepository(id, in: space.id, to: field.stringValue)
            }
        case .remove:
            guard let window else { return }
            let alert = NSAlert()
            alert.messageText = "Remove “\(repository.displayName)” from \(space.name)?"
            alert.informativeText = "Only Catalog's list changes. The folder, its files and its agents stay on disk."
            alert.addButton(withTitle: "Remove")
            alert.addButton(withTitle: "Cancel")
            alert.beginSheetModal(for: window) { [weak self] response in
                guard response == .alertFirstButtonReturn else { return }
                self?.store.removeRepository(id, from: space.id)
            }
        case .locate:
            let panel = NSOpenPanel()
            panel.canChooseFiles = false; panel.canChooseDirectories = true
            panel.message = "Where is “\(repository.displayName)” now? It was at \(repository.path)."
            panel.prompt = "Locate"
            guard panel.runModal() == .OK, let url = panel.url else { return }
            store.relocateRepository(id, in: space.id, to: url)
            reloadRepositories()
            activateRepository(url, expand: true)
        }
    }
}

extension AgentContext {
    /// Scopes a turn for an agent living in `repository`: when that
    /// repository isn't in the window's workspace, the agent sees neither
    /// the workspace's repositories nor a tab whose file belongs only to
    /// workspaces the agent's repository isn't in.
    mutating func scope(toRepository repository: URL) {
        let parts = repository.standardizedFileURL.pathComponents
        func inside(_ url: URL) -> Bool { url.standardizedFileURL.pathComponents.starts(with: parts) }
        if !workspaceRepositories.contains(where: { $0.standardizedFileURL.pathComponents == parts }) {
            workspaceSummary = nil
            workspaceRepositories = []
        }
        guard let fileURL, !inside(fileURL) else { return }
        let store = WorkspaceGroupStore.shared
        let agentWorkspaces = Set(store.workspaces(containing: repository).map(\.id))
        let fileWorkspaces = Set(store.workspaces(containing: fileURL).map(\.id))
        if !fileWorkspaces.isEmpty, fileWorkspaces.isDisjoint(with: agentWorkspaces) {
            self = AgentContext(kind: .other, title: "a tab from another workspace", workingDirectory: workingDirectory)
        }
    }
}

