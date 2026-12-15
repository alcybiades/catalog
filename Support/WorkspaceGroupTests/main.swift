import Foundation

// Workspaces: the model (one root directory each), its persistence and the
// upgrades from versions 1 and 2 (see docs/workspaces.md). Pure logic, no
// windows.

precondition(AppState.isTesting, "Compile with -D CATALOG_TESTING before running workspace group tests")
setbuf(stdout, nil)
var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}
/// Store notifications arrive on a later turn of the main queue.
func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.05)) }

let fixture = FileManager.default.temporaryDirectory
    .appendingPathComponent("catalog-workspace-groups-\(UUID().uuidString)").resolvingSymlinksInPath()
defer { try? FileManager.default.removeItem(at: fixture) }
func folder(_ name: String) -> URL {
    let url = fixture.appendingPathComponent(name, isDirectory: true)
    try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.standardizedFileURL
}
func scratchDefaults() -> (UserDefaults, String) {
    let suite = "com.grant.catalog.tests.groups.\(UUID().uuidString)"
    return (UserDefaults(suiteName: suite)!, suite)
}
var suites: [String] = []
defer { for suite in suites { UserDefaults.standard.removePersistentDomain(forName: suite) } }
func created(_ result: Result<WorkspaceGroup, WorkspaceRootError>) -> WorkspaceGroup? {
    if case .success(let group) = result { return group }
    return nil
}
func refused(_ result: Result<WorkspaceGroup, WorkspaceRootError>) -> WorkspaceRootError? {
    if case .failure(let error) = result { return error }
    return nil
}

let notes = folder("Notes"), taxes = folder("Taxes"), story = folder("Story Bible")
let lone = fixture.appendingPathComponent("Lone.md")
try "# Lone\n".write(to: lone, atomically: true, encoding: .utf8)

// MARK: - Local mode: no workspaces by default

do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    defaults.set([["workspace": notes.path, "files": []], ["workspace": taxes.path]], forKey: "sessionWindows")
    defaults.set([lone.path, story.path, notes.path], forKey: "recentFiles")
    let store = WorkspaceGroupStore(defaults: defaults)
    check("first launch makes no workspace", store.workspaces.isEmpty && store.current == nil)
    check("first launch leaves the recent files alone", defaults.stringArray(forKey: "recentFiles") == [lone.path, story.path, notes.path])
    check("a fresh library is version 3", store.library.version == 3 && WorkspaceLibrary.currentVersion == 3)
}

// MARK: - Upgrading versions 1 and 2

/// Stores a version 1 or 2 library: workspaces of repositories.
func storeLegacy(version: Int, _ groups: [(id: UUID, name: String, symbol: String, color: String, paths: [String])],
                 current: UUID?, in defaults: UserDefaults) {
    let object: [String: Any] = [
        "version": version,
        "current": current?.uuidString as Any,
        "workspaces": groups.map { group in
            ["id": group.id.uuidString, "name": group.name, "symbol": group.symbol, "color": group.color,
             "repositories": group.paths.map { ["id": UUID().uuidString, "path": $0] }] as [String: Any]
        },
    ].filter { !($0.value is NSNull) && ($0.key != "current" || current != nil) }
    defaults.set(try! JSONSerialization.data(withJSONObject: object), forKey: WorkspaceGroupStore.defaultsKey)
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let id = UUID()
    storeLegacy(version: 1, [(id, "Personal", "house", "blue", [notes.path, taxes.path, story.path])], current: id, in: defaults)
    defaults.set([lone.path, story.path], forKey: "recentFiles")
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v1: the untouched auto-made Personal workspace is dissolved", store.workspaces.isEmpty && store.current == nil && store.library.version == 3)
    check("v1: its folders join the end of the recent files, once",
          defaults.stringArray(forKey: "recentFiles") == [lone.path, story.path, notes.path, taxes.path])
    let again = WorkspaceGroupStore(defaults: defaults)
    check("upgrades run once (the result is saved)", again.library == store.library && defaults.stringArray(forKey: "recentFiles")?.count == 4)
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let home = UUID()
    storeLegacy(version: 1, [(home, "Home", "house", "blue", [notes.path])], current: nil, in: defaults)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v1: a shaped workspace with one folder becomes a workspace rooted there, current as v1 meant",
          store.workspaces.map(\.id) == [home] && store.workspaces.first?.root == notes.path && store.current?.id == home)
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let film = UUID(), personal = UUID(), empty = UUID(), clash = UUID(), inner = UUID()
    storeLegacy(version: 2, [(film, "Starchild", "film", "orange", [story.path]),
                             (personal, "Personal", "house", "blue", [notes.path, taxes.path]),
                             (empty, "Empty", "star", "teal", []),
                             (clash, "Copy", "star", "red", [story.path]),
                             (inner, "Inner", "star", "pink", [story.appendingPathComponent("Act One").path])],
                current: personal, in: defaults)
    defaults.set([lone.path], forKey: "recentFiles")
    let store = WorkspaceGroupStore(defaults: defaults)
    let starchild = store.workspace(film)
    check("v2: a workspace with one repository keeps it as its root, with its id, name, icon and colour",
          starchild.map { $0.root == story.path && $0.name == "Starchild" && $0.symbol == "film" && $0.color == "orange" } == true)
    check("v2: none or several repositories can't be one folder: dissolved",
          store.workspace(personal) == nil && store.workspace(empty) == nil)
    check("v2: a root already taken, or inside one, is dissolved too", store.workspace(clash) == nil && store.workspace(inner) == nil)
    check("v2: only the convertible workspace is left", store.workspaces.map(\.id) == [film] && store.library.version == 3)
    check("v2: a dissolved current workspace leaves new windows Local", store.current == nil)
    check("v2: dissolved folders are appended to the recent files without duplicates",
          defaults.stringArray(forKey: "recentFiles") == [lone.path, notes.path, taxes.path, story.path, story.appendingPathComponent("Act One").path])
    check("v2: no folder or file is touched", [notes, taxes, story, lone].allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let made = UUID()
    storeLegacy(version: 2, [(made, "Personal", "house", "blue", [notes.path])], current: made, in: defaults)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v2: a Personal workspace the user made with one folder is kept", store.workspace(made)?.root == notes.path && store.current?.id == made)
}
do {
    // A later version may add fields (a remote binding, say).
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let id = UUID()
    let json = """
    {"version":3,"current":"\(id.uuidString)","workspaces":[{"id":"\(id.uuidString)","name":"Team","symbol":"star","color":"teal",
     "root":"\(notes.path)","remote":{"provider":"example"}}]}
    """
    defaults.set(Data(json.utf8), forKey: WorkspaceGroupStore.defaultsKey)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("unknown fields (a future remote binding) don't break loading", store.workspaces.map(\.name) == ["Team"] && store.current?.id == id)
}

// MARK: - Creating, editing and persistence

let (defaults, suite) = scratchDefaults(); suites.append(suite)
let store = WorkspaceGroupStore(defaults: defaults)
var notified = 0
let observer = NotificationCenter.default.addObserver(forName: WorkspaceGroupStore.didChange, object: store, queue: nil) { _ in notified += 1 }
let starchild = created(store.addWorkspace(root: story, symbol: "film", color: "orange"))!
settle()
check("a workspace is made from a folder, named after it by default, and notifies",
      starchild.name == "Story Bible" && starchild.root == story.path && notified == 1)
check("making one doesn't make it current", store.current == nil)
let personal = created(store.addWorkspace(root: notes, name: "  Personal ", symbol: "house", color: "blue"))!
check("a given name is trimmed", personal.name == "Personal")
check("ids are unique and stable", starchild.id != personal.id && store.workspace(starchild.id)?.id == starchild.id)
check("a folder backs at most one workspace", refused(store.addWorkspace(root: story)) == .alreadyWorkspace("Story Bible"))
let act = folder("Story Bible/Act One")
check("a root inside another workspace's root is refused", refused(store.addWorkspace(root: act)) == .insideWorkspace("Story Bible"))
check("a root holding another workspace's root is refused", refused(store.addWorkspace(root: fixture)) == .containsWorkspace("Story Bible"))
check("a file can't be a root", refused(store.addWorkspace(root: lone)) == .notAFolder)
check("a missing folder can't be a root", refused(store.addWorkspace(root: fixture.appendingPathComponent("Nowhere"))) == .notAFolder)
check("a sibling with a longer name is not inside", store.validateRoot(folder("Story Bible Archive")) == nil)
let alias = fixture.appendingPathComponent("Alias")
try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: story)
check("a symlink to a root counts as that root", store.validateRoot(alias) == .alreadyWorkspace("Story Bible"))
check("refused messages are clear", WorkspaceRootError.insideWorkspace("Story Bible").message.contains("inside the workspace “Story Bible”"))
check("the store finds the workspace holding a file", store.workspace(containing: act.appendingPathComponent("Scene.md"))?.id == starchild.id
      && store.workspace(containing: taxes.appendingPathComponent("a.md")) == nil
      && store.workspace(containing: fixture.appendingPathComponent("Story Bible Archive/x.md")) == nil)

store.renameWorkspace(starchild.id, to: "")
check("a workspace keeps its name when renamed to nothing", store.workspace(starchild.id)?.name == "Story Bible")
store.renameWorkspace(starchild.id, to: "Starchild")
store.setAppearance(starchild.id, symbol: "sparkles", color: "teal")
check("rename and appearance apply", store.workspace(starchild.id).map { $0.name == "Starchild" && $0.symbol == "sparkles" && $0.color == "teal" } == true)
store.moveWorkspace(personal.id, to: 0)
check("workspaces reorder", store.workspaces.map(\.id) == [personal.id, starchild.id])
store.setCurrent(starchild.id)
check("the current workspace is remembered", store.current?.id == starchild.id)

let reloaded = WorkspaceGroupStore(defaults: defaults)
check("everything persists across a relaunch", reloaded.library == store.library)
let encoded = String(data: defaults.data(forKey: WorkspaceGroupStore.defaultsKey)!, encoding: .utf8)!
check("the saved library is version 3 JSON with stable ids and a root, no repositories",
      encoded.contains("\"version\":3") && encoded.contains(starchild.id.uuidString) && encoded.contains("\"root\"")
      && !encoded.contains("repositories"))

// MARK: - Moved, renamed and missing roots

let renamed = fixture.appendingPathComponent("Story Bible (2027)")
try FileManager.default.removeItem(at: alias)
try FileManager.default.moveItem(at: story, to: renamed)
check("a renamed root is found through its bookmark",
      store.resolve(store.workspace(starchild.id)!)?.resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path)
settle()
check("its new path is remembered", store.workspace(starchild.id)?.rootURL.resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path)
let moved = folder("Archive").appendingPathComponent("Story Bible (2027)")
try FileManager.default.moveItem(at: renamed, to: moved)
check("a moved root is found too", store.resolve(store.workspace(starchild.id)!)?.resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path)
try FileManager.default.removeItem(at: moved)
check("a deleted root is missing, not an error", store.resolve(store.workspace(starchild.id)!) == nil && store.workspace(starchild.id) != nil)
check("locating it inside another workspace is refused", store.relocateWorkspace(starchild.id, to: folder("Notes/Inner")) == .insideWorkspace("Personal"))
let replacement = folder("Starchild 2")
check("a missing root can be located again, keeping its id", store.relocateWorkspace(starchild.id, to: replacement) == nil
      && store.resolve(store.workspace(starchild.id)!)?.path == replacement.path)

// MARK: - Removing

store.removeWorkspace(starchild.id)
check("removing the current workspace forgets it; new windows open Local",
      store.workspaces.map(\.id) == [personal.id] && store.current == nil)
check("removing never touches the folder", FileManager.default.fileExists(atPath: replacement.path))
check("its folder can now be a root again", store.validateRoot(replacement) == nil)
store.setCurrent(personal.id)
store.setCurrent(UUID())
check("an unknown current id is ignored", store.current?.id == personal.id)
store.removeWorkspace(personal.id)
check("the last workspace can be removed: only Local is left", store.workspaces.isEmpty && store.current == nil)
check("an empty library persists as empty", WorkspaceGroupStore(defaults: defaults).workspaces.isEmpty)
NotificationCenter.default.removeObserver(observer)

print(failures == 0 ? "All workspace group tests passed" : "\(failures) workspace group test(s) failed")
exit(failures == 0 ? 0 : 1)
