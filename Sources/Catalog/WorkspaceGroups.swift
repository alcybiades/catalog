import Foundation

// Workspaces (see docs/workspaces.md).
//
// A *workspace* is one root directory on disk, made on purpose, with a name,
// icon and colour: like a git repository, and later replicated to a cloud
// store for other devices and collaborators (not built yet). In code it is
// `WorkspaceGroup`, because the older `Workspace` class (Workspace.swift)
// already means "one open folder's file index", which is what a window
// showing the root uses. The rename is deliberately left for later.

/// Which workspace on Catalog Cloud a workspace syncs with, from this Mac
/// (docs/sync.md).
struct CloudBinding: Codable, Equatable {
    var workspace: UUID
    var organization: UUID
    /// Names this binding's saved sync state. Turning sync on again makes a
    /// new one, so an old state is never compared with a newer folder.
    var state = UUID()
}

/// A workspace: one root directory, with a name, an icon and a colour.
struct WorkspaceGroup: Codable, Equatable, Identifiable {
    /// Stable across renames and moves, so sync can attach later.
    let id: UUID
    var name: String
    /// An SF Symbol name.
    var symbol: String
    /// A key of `WorkspaceGroup.colors`.
    var color: String
    /// The root directory's last known location.
    var root: String
    /// A Finder bookmark of the root, which follows it when it moves or is
    /// renamed on the same volume.
    var rootBookmark: Data?
    /// Set while the workspace syncs; most don't.
    var cloud: CloudBinding?

    init(id: UUID = UUID(), name: String, symbol: String = "house", color: String = "blue", root: URL) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.color = color
        self.root = root.standardizedFileURL.path
        self.rootBookmark = Self.bookmark(for: root)
    }

    var rootURL: URL { URL(fileURLWithPath: root, isDirectory: true) }

    static let symbols = ["house", "person.crop.circle", "star", "sparkles", "film", "book", "briefcase",
                          "heart", "leaf", "airplane", "building.2", "chart.line.uptrend.xyaxis",
                          "paintpalette", "music.note", "graduationcap", "hammer"]
    /// Colour keys and their sRGB hex values.
    static let colors: [(key: String, hex: UInt32)] = [
        ("blue", 0x4A7FE0), ("purple", 0x8A63D2), ("pink", 0xD8589A), ("red", 0xD9534F),
        ("orange", 0xE08A3C), ("yellow", 0xC9A227), ("green", 0x4CA66B), ("teal", 0x3A9CA6), ("gray", 0x7D8590),
    ]

    static func bookmark(for url: URL) -> Data? {
        try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Whether `url` is the root or inside it (by its last known path).
    func contains(_ url: URL) -> Bool {
        Self.isWithin(url.standardizedFileURL.path, root)
    }

    /// Whether `path` is `ancestor` or inside it, by whole path components.
    static func isWithin(_ path: String, _ ancestor: String) -> Bool {
        URL(fileURLWithPath: path).standardizedFileURL.pathComponents
            .starts(with: URL(fileURLWithPath: ancestor).standardizedFileURL.pathComponents)
    }
}

/// Everything the store persists, versioned for later migrations.
///
/// Version 3: a workspace is one root directory. Version 2 made workspaces
/// optional (a window with none is "Local", the default; `current == nil`
/// means new windows open Local). Versions 1 and 2 held lists of
/// repositories (`LegacyWorkspaceLibrary`).
struct WorkspaceLibrary: Codable, Equatable {
    static let currentVersion = 3
    var version = WorkspaceLibrary.currentVersion
    var workspaces: [WorkspaceGroup]
    /// The workspace new windows open in: the one last used, or nil for Local.
    var current: UUID?
}

/// The version 1 and 2 shape, read only to upgrade it.
struct LegacyWorkspaceLibrary: Decodable {
    struct Repository: Decodable {
        let id: UUID
        let path: String
        let bookmark: Data?
    }
    struct Group: Decodable {
        let id: UUID
        let name: String
        let symbol: String
        let color: String
        let repositories: [Repository]
    }
    let version: Int
    let workspaces: [Group]
    let current: UUID?
}

/// Why a folder can't become a workspace's root.
enum WorkspaceRootError: Error, Equatable {
    case notAFolder
    case alreadyWorkspace(String)
    case insideWorkspace(String)
    case containsWorkspace(String)

    var message: String {
        switch self {
        case .notAFolder: "Choose a folder for the workspace."
        case .alreadyWorkspace(let name): "This folder is already the workspace “\(name)”."
        case .insideWorkspace(let name): "This folder is inside the workspace “\(name)”. A workspace can't sit inside another one."
        case .containsWorkspace(let name): "This folder contains the workspace “\(name)”. A workspace can't hold another one."
        }
    }
}

/// The app's workspaces, in this device's settings. One instance for the
/// app (`shared`); tests make their own over a scratch `UserDefaults`.
///
/// Workspaces are opt-in; opening a folder never needs one. See
/// docs/workspaces.md.
final class WorkspaceGroupStore {
    /// Posted on the main queue (asynchronously) after anything changes.
    static let didChange = Notification.Name("CatalogWorkspaceGroupsDidChange")
    static let defaultsKey = "workspaceGroups"

    static let shared = WorkspaceGroupStore(defaults: AppState.defaults)

    private let defaults: UserDefaults
    private(set) var library: WorkspaceLibrary

    init(defaults: UserDefaults) {
        self.defaults = defaults
        library = WorkspaceLibrary(workspaces: [])
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return }
        struct Probe: Decodable { let version: Int }
        let version = (try? JSONDecoder().decode(Probe.self, from: data))?.version ?? 0
        if version >= WorkspaceLibrary.currentVersion {
            if let stored = try? JSONDecoder().decode(WorkspaceLibrary.self, from: data) { library = stored }
        } else if let legacy = try? JSONDecoder().decode(LegacyWorkspaceLibrary.self, from: data) {
            library = Self.upgrade(legacy, defaults: defaults)
            save()
        }
    }

    var workspaces: [WorkspaceGroup] { library.workspaces }
    /// The workspace new windows open in, or nil for Local.
    var current: WorkspaceGroup? { workspace(library.current) }

    func workspace(_ id: UUID?) -> WorkspaceGroup? {
        guard let id else { return nil }
        return library.workspaces.first { $0.id == id }
    }

    /// The workspace whose root holds `url` (roots never nest, so at most one).
    func workspace(containing url: URL) -> WorkspaceGroup? {
        library.workspaces.first { $0.contains(url) }
    }

    // MARK: Migration

    /// Whether `group` is the "Personal" workspace version 1 made by itself
    /// on first launch, with its name, icon and colour untouched.
    static func isUntouchedAutoMigration(name: String, symbol: String, color: String) -> Bool {
        name == "Personal" && symbol == "house" && color == "blue"
    }

    /// Versions 1 and 2 → 3. Nothing on disk is touched (files, agents,
    /// chats); a dissolved workspace's folders join the end of the recent
    /// files so Open Recent still reaches them, and windows that showed it
    /// restore Local on the folder they had active (their saved `space` no
    /// longer resolves).
    ///
    /// - Version 1: a library holding only the untouched auto-made
    ///   "Personal" is dissolved; a kept one without a current workspace
    ///   keeps opening its first.
    /// - Version 2: a workspace with exactly one repository keeps it as its
    ///   root (same id, name, icon, colour). One with none or several can't
    ///   become one directory and is dissolved, as is one whose folder is,
    ///   holds or sits inside an earlier workspace's root.
    static func upgrade(_ old: LegacyWorkspaceLibrary, defaults: UserDefaults) -> WorkspaceLibrary {
        var dissolvedPaths: [String] = []
        var groups = old.workspaces
        var current = old.current
        if old.version < 2 {
            if groups.count == 1, let only = groups.first,
               isUntouchedAutoMigration(name: only.name, symbol: only.symbol, color: only.color) {
                dissolvedPaths += only.repositories.map(\.path)
                groups = []
            } else if !groups.contains(where: { $0.id == current }) {
                current = groups.first?.id
            }
        }
        var kept: [WorkspaceGroup] = []
        for group in groups {
            if group.repositories.count == 1, let repository = group.repositories.first,
               !kept.contains(where: { overlaps($0.root, repository.path) }) {
                var converted = WorkspaceGroup(id: group.id, name: group.name, symbol: group.symbol, color: group.color,
                                               root: URL(fileURLWithPath: repository.path))
                converted.rootBookmark = repository.bookmark ?? converted.rootBookmark
                kept.append(converted)
            } else {
                dissolvedPaths += group.repositories.map(\.path)
            }
        }
        if !dissolvedPaths.isEmpty {
            var recents = defaults.stringArray(forKey: "recentFiles") ?? []
            for path in dissolvedPaths where !recents.contains(path) { recents.append(path) }
            defaults.set(recents, forKey: "recentFiles")
        }
        if !kept.contains(where: { $0.id == current }) { current = nil }
        return WorkspaceLibrary(workspaces: kept, current: current)
    }

    /// Whether two folders are the same or one holds the other.
    static func overlaps(_ a: String, _ b: String) -> Bool {
        WorkspaceGroup.isWithin(a, b) || WorkspaceGroup.isWithin(b, a)
    }

    // MARK: Roots

    /// Why `url` can't be a workspace's root (ignoring workspace
    /// `excluding`, when moving one), or nil when it can. Symlinks are
    /// resolved so an alias of a root counts as that root.
    func validateRoot(_ url: URL, excluding: UUID? = nil) -> WorkspaceRootError? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue,
              (try? url.resourceValues(forKeys: [.isPackageKey]).isPackage) != true else { return .notAFolder }
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path
        for group in library.workspaces where group.id != excluding {
            let root = (resolve(group) ?? group.rootURL).standardizedFileURL.resolvingSymlinksInPath().path
            if root == candidate { return .alreadyWorkspace(group.name) }
            if WorkspaceGroup.isWithin(candidate, root) { return .insideWorkspace(group.name) }
            if WorkspaceGroup.isWithin(root, candidate) { return .containsWorkspace(group.name) }
        }
        return nil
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

    /// Makes a workspace of the folder at `root` (which must exist; see
    /// `validateRoot`). The name defaults to the folder's.
    func addWorkspace(root: URL, name: String? = nil, symbol: String = "star", color: String = "purple") -> Result<WorkspaceGroup, WorkspaceRootError> {
        if let error = validateRoot(root) { return .failure(error) }
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let group = WorkspaceGroup(name: trimmed.isEmpty ? root.lastPathComponent : trimmed, symbol: symbol, color: color,
                                   root: root.standardizedFileURL)
        commit { $0.workspaces.append(group) }
        return .success(group)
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

    /// Turns syncing on, or off with nil. Files stay as they are either way.
    func setCloud(_ id: UUID, _ binding: CloudBinding?) {
        update(id) { $0.cloud = binding }
    }

    /// Moves a workspace to `index` in the list.
    func moveWorkspace(_ id: UUID, to index: Int) {
        commit { library in
            guard let from = library.workspaces.firstIndex(where: { $0.id == id }) else { return }
            let group = library.workspaces.remove(at: from)
            library.workspaces.insert(group, at: max(0, min(index, library.workspaces.count)))
        }
    }

    /// Forgets a workspace. Its folder, files, agents and chats stay on
    /// disk. The last one can go too: Local is always there.
    func removeWorkspace(_ id: UUID) {
        commit { library in
            library.workspaces.removeAll { $0.id == id }
            if library.current == id { library.current = nil }
        }
    }

    /// Points a workspace at its root after the user located it (it went
    /// missing). The same rules as a new root apply.
    @discardableResult
    func relocateWorkspace(_ id: UUID, to url: URL) -> WorkspaceRootError? {
        if let error = validateRoot(url, excluding: id) { return error }
        update(id) { group in
            group.root = url.standardizedFileURL.path
            group.rootBookmark = WorkspaceGroup.bookmark(for: url)
        }
        return nil
    }

    // MARK: Resolving roots

    /// Where the workspace's root is now, or nil when it's missing. A
    /// folder moved or renamed is found through its bookmark, and the new
    /// path is remembered.
    func resolve(_ group: WorkspaceGroup) -> URL? {
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: group.root, isDirectory: &isDirectory), isDirectory.boolValue {
            return group.rootURL
        }
        guard let bookmark = group.rootBookmark else { return nil }
        var stale = false
        guard let found = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                   relativeTo: nil, bookmarkDataIsStale: &stale),
              FileManager.default.fileExists(atPath: found.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
        let moved = found.standardizedFileURL
        update(group.id) { group in
            group.root = moved.path
            if stale { group.rootBookmark = WorkspaceGroup.bookmark(for: moved) }
        }
        return moved
    }

    #if CATALOG_TESTING
    func replaceForTesting(_ library: WorkspaceLibrary) { commit { $0 = library } }
    #endif

    /// Test mode: replaces the library with `[{"name", "symbol"?, "color"?,
    /// "root": path}]` (the older `"repositories": [path]` with one path is
    /// read as its root), the first current.
    func loadFixture(_ url: URL) {
        guard AppState.isTesting, let data = try? Data(contentsOf: url),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        let groups = entries.compactMap { entry -> WorkspaceGroup? in
            guard let root = entry["root"] as? String ?? (entry["repositories"] as? [String]).flatMap({ $0.count == 1 ? $0[0] : nil })
            else { return nil }
            return WorkspaceGroup(name: entry["name"] as? String ?? "Untitled", symbol: entry["symbol"] as? String ?? "house",
                                  color: entry["color"] as? String ?? "blue", root: URL(fileURLWithPath: root))
        }
        guard !groups.isEmpty else { return }
        commit { $0 = WorkspaceLibrary(workspaces: groups, current: groups[0].id) }
    }
}
