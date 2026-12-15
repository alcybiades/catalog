import Foundation

// Workspaces and repositories (see docs/workspaces.md).
//
// Naming: in the UI a *Workspace* is a named, ordered list of *Repositories*
// (folders). In code that is `WorkspaceGroup` and `Repository`, because the
// older `Workspace` class (Workspace.swift) already means "one open folder's
// file index", which is what a repository shown in a window uses. The rename
// is deliberately left for later.

/// One folder in a workspace. Agents, their memory, chats and permission
/// scope stay keyed by the folder itself, exactly as before.
struct Repository: Codable, Equatable, Identifiable {
    /// Stable across moves and renames, so sync can attach later.
    let id: UUID
    /// Last known location.
    var path: String
    /// A Finder bookmark, which follows the folder when it moves or is
    /// renamed on the same volume.
    var bookmark: Data?
    /// A name shown instead of the folder's own.
    var customName: String?

    init(id: UUID = UUID(), url: URL, customName: String? = nil) {
        self.id = id
        self.path = url.standardizedFileURL.path
        self.bookmark = Repository.bookmark(for: url)
        self.customName = customName
    }

    var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
    var displayName: String {
        if let customName, !customName.trimmingCharacters(in: .whitespaces).isEmpty { return customName }
        return url.lastPathComponent
    }

    static func bookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }
}

/// A workspace: a named, ordered list of repositories with an icon and
/// colour. Personal life and Starchild, say.
struct WorkspaceGroup: Codable, Equatable, Identifiable {
    let id: UUID
    var name: String
    /// An SF Symbol name.
    var symbol: String
    /// A key of `WorkspaceGroup.colors`.
    var color: String
    var repositories: [Repository]

    init(id: UUID = UUID(), name: String, symbol: String = "house", color: String = "blue", repositories: [Repository] = []) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.color = color
        self.repositories = repositories
    }

    static let symbols = ["house", "person.crop.circle", "star", "sparkles", "film", "book", "briefcase",
                          "heart", "leaf", "airplane", "building.2", "chart.line.uptrend.xyaxis",
                          "paintpalette", "music.note", "graduationcap", "hammer"]
    /// Colour keys and their sRGB hex values.
    static let colors: [(key: String, hex: UInt32)] = [
        ("blue", 0x4A7FE0), ("purple", 0x8A63D2), ("pink", 0xD8589A), ("red", 0xD9534F),
        ("orange", 0xE08A3C), ("yellow", 0xC9A227), ("green", 0x4CA66B), ("teal", 0x3A9CA6), ("gray", 0x7D8590),
    ]

    /// The deepest repository containing `url` (repositories may nest).
    func repository(containing url: URL) -> Repository? {
        let parts = url.standardizedFileURL.pathComponents
        return repositories
            .filter { parts.starts(with: $0.url.standardizedFileURL.pathComponents) }
            .max { $0.url.pathComponents.count < $1.url.pathComponents.count }
    }
}

/// Everything the store persists, versioned for later migrations.
///
/// Version 2: workspaces are optional. A window may show none ("Local"),
/// and that is the default; `current == nil` means new windows open Local.
/// Version 1 always held at least one, auto-made as "Personal".
struct WorkspaceLibrary: Codable, Equatable {
    static let currentVersion = 2
    var version = WorkspaceLibrary.currentVersion
    var workspaces: [WorkspaceGroup]
    /// The workspace new windows open in: the one last used, or nil for Local.
    var current: UUID?
}

/// The app's workspaces, in this device's settings. One instance for the
/// app (`shared`); tests make their own over a scratch `UserDefaults`.
///
/// Workspaces are opt-in (meant for shared, later cloud-backed file
/// systems); opening a folder never needs one. See docs/workspaces.md.
final class WorkspaceGroupStore {
    /// Posted on the main queue (asynchronously) after anything changes.
    static let didChange = Notification.Name("CatalogWorkspaceGroupsDidChange")
    static let defaultsKey = "workspaceGroups"

    static let shared = WorkspaceGroupStore(defaults: AppState.defaults)

    private let defaults: UserDefaults
    private(set) var library: WorkspaceLibrary

    init(defaults: UserDefaults) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let stored = try? JSONDecoder().decode(WorkspaceLibrary.self, from: data) {
            library = stored
            if stored.version < WorkspaceLibrary.currentVersion {
                library = Self.upgrade(stored, defaults: defaults)
                save()
            }
        } else {
            // No workspaces until the user makes one: every window is Local.
            library = WorkspaceLibrary(workspaces: [])
        }
    }

    var workspaces: [WorkspaceGroup] { library.workspaces }
    /// The workspace new windows open in, or nil for Local.
    var current: WorkspaceGroup? { workspace(library.current) }

    func workspace(_ id: UUID?) -> WorkspaceGroup? {
        guard let id else { return nil }
        return library.workspaces.first { $0.id == id }
    }

    /// Every workspace holding a repository that contains `url`.
    func workspaces(containing url: URL) -> [WorkspaceGroup] {
        library.workspaces.filter { $0.repository(containing: url) != nil }
    }

    // MARK: Migration

    /// Whether `group` is the "Personal" workspace version 1 made by itself
    /// on first launch, with its name, icon and colour untouched.
    static func isUntouchedAutoMigration(_ group: WorkspaceGroup) -> Bool {
        group.name == "Personal" && group.symbol == "house" && group.color == "blue"
    }

    /// Version 1 → 2. A library holding only the auto-made "Personal"
    /// workspace is dissolved: the library becomes empty, windows that
    /// showed it restore Local on the folder they had active (their saved
    /// `space` no longer resolves), and its folders join the end of the
    /// recent files so Open Recent still reaches them. Any other library is
    /// kept as it is. Files, agents and chats are never touched.
    static func upgrade(_ old: WorkspaceLibrary, defaults: UserDefaults) -> WorkspaceLibrary {
        guard old.workspaces.count == 1, let only = old.workspaces.first, isUntouchedAutoMigration(only) else {
            var kept = old
            kept.version = WorkspaceLibrary.currentVersion
            if !kept.workspaces.contains(where: { $0.id == kept.current }) { kept.current = kept.workspaces.first?.id }
            return kept
        }
        var recents = defaults.stringArray(forKey: "recentFiles") ?? []
        for repository in only.repositories where !recents.contains(repository.path) {
            recents.append(repository.path)
        }
        defaults.set(recents, forKey: "recentFiles")
        return WorkspaceLibrary(workspaces: [], current: nil)
    }

    // MARK: Changes

    private func save() {
        if let data = try? JSONEncoder().encode(library) { defaults.set(data, forKey: Self.defaultsKey) }
    }

    private func commit(_ change: (inout WorkspaceLibrary) -> Void) {
        var next = library
        change(&next)
        guard next != library else { return }
        library = next
        save()
        // Always on a later turn of the main queue, so a window reacting to
        // it is never re-entered mid-change (resolving a moved folder commits).
        DispatchQueue.main.async { NotificationCenter.default.post(name: Self.didChange, object: self) }
    }

    private func update(_ id: UUID, _ change: @escaping (inout WorkspaceGroup) -> Void) {
        commit { library in
            guard let index = library.workspaces.firstIndex(where: { $0.id == id }) else { return }
            change(&library.workspaces[index])
        }
    }

    /// The workspace new windows open in; nil for Local.
    func setCurrent(_ id: UUID?) {
        guard id == nil || workspace(id) != nil else { return }
        commit { $0.current = id }
    }

    @discardableResult
    func addWorkspace(name: String, symbol: String = "star", color: String = "purple") -> WorkspaceGroup {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let group = WorkspaceGroup(name: trimmed.isEmpty ? "Untitled" : trimmed, symbol: symbol, color: color)
        commit { $0.workspaces.append(group) }
        return group
    }

    func renameWorkspace(_ id: UUID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update(id) { $0.name = trimmed }
    }

    func setAppearance(_ id: UUID, symbol: String? = nil, color: String? = nil) {
        update(id) { group in
            if let symbol { group.symbol = symbol }
            if let color { group.color = color }
        }
    }

    /// Moves a workspace to `index` in the list.
    func moveWorkspace(_ id: UUID, to index: Int) {
        commit { library in
            guard let from = library.workspaces.firstIndex(where: { $0.id == id }) else { return }
            let group = library.workspaces.remove(at: from)
            library.workspaces.insert(group, at: max(0, min(index, library.workspaces.count)))
        }
    }

    /// Forgets a workspace. Its folders stay on disk. The last one can go
    /// too: Local is always there.
    func removeWorkspace(_ id: UUID) {
        commit { library in
            library.workspaces.removeAll { $0.id == id }
            if library.current == id { library.current = nil }
        }
    }

    /// Adds `url` to the workspace (once), returning its repository.
    @discardableResult
    func addRepository(_ url: URL, to id: UUID) -> Repository? {
        let url = url.standardizedFileURL
        if let existing = workspace(id)?.repositories.first(where: { $0.url.standardizedFileURL.path == url.path }) { return existing }
        guard workspace(id) != nil else { return nil }
        let repository = Repository(url: url)
        update(id) { $0.repositories.append(repository) }
        return repository
    }

    /// Forgets a repository. Never touches its files.
    func removeRepository(_ repositoryID: UUID, from id: UUID) {
        update(id) { $0.repositories.removeAll { $0.id == repositoryID } }
    }

    func renameRepository(_ repositoryID: UUID, in id: UUID, to name: String?) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        update(id) { group in
            guard let index = group.repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
            group.repositories[index].customName = trimmed?.isEmpty == false ? trimmed : nil
        }
    }

    func moveRepository(_ repositoryID: UUID, in id: UUID, to index: Int) {
        update(id) { group in
            guard let from = group.repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
            let repository = group.repositories.remove(at: from)
            group.repositories.insert(repository, at: max(0, min(index, group.repositories.count)))
        }
    }

    /// Points a repository at a folder the user located after it went missing.
    func relocateRepository(_ repositoryID: UUID, in id: UUID, to url: URL) {
        update(id) { group in
            guard let index = group.repositories.firstIndex(where: { $0.id == repositoryID }) else { return }
            group.repositories[index].path = url.standardizedFileURL.path
            group.repositories[index].bookmark = Repository.bookmark(for: url)
        }
    }

    // MARK: Resolving folders

    /// Where the repository's folder is now, or nil when it's missing. A
    /// folder moved or renamed is found through its bookmark, and the new
    /// path is remembered.
    func resolve(_ repository: Repository) -> URL? {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: repository.path, isDirectory: &isDirectory), isDirectory.boolValue {
            return repository.url
        }
        guard let bookmark = repository.bookmark else { return nil }
        var stale = false
        guard let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                   relativeTo: nil, bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: found.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let moved = found.standardizedFileURL
        commit { library in
            for w in library.workspaces.indices {
                for r in library.workspaces[w].repositories.indices where library.workspaces[w].repositories[r].id == repository.id {
                    library.workspaces[w].repositories[r].path = moved.path
                    if stale { library.workspaces[w].repositories[r].bookmark = Repository.bookmark(for: moved) }
                }
            }
        }
        return moved
    }

    #if CATALOG_TESTING
    func replaceForTesting(_ library: WorkspaceLibrary) { commit { $0 = library } }
    #endif

    /// Test mode: replaces the library with `[{"name", "symbol"?, "color"?,
    /// "repositories": [path]}]`, the first current.
    func loadFixture(_ url: URL) {
        guard AppState.isTesting, let data = try? Data(contentsOf: url),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        let groups = entries.map { entry in
            WorkspaceGroup(name: entry["name"] as? String ?? "Untitled", symbol: entry["symbol"] as? String ?? "house",
                           color: entry["color"] as? String ?? "blue",
                           repositories: (entry["repositories"] as? [String] ?? []).map { Repository(url: URL(fileURLWithPath: $0)) })
        }
        guard !groups.isEmpty else { return }
        commit { $0 = WorkspaceLibrary(workspaces: groups, current: groups[0].id) }
    }
}
