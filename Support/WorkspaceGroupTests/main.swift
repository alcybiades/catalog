import Foundation

// Workspaces and repositories: the model, its persistence and the
// first-launch migration (see docs/workspaces.md). Pure logic, no windows.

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

// MARK: - Local mode: no workspaces by default

let notes = folder("Notes"), taxes = folder("Taxes"), story = folder("Story Bible")
let lone = fixture.appendingPathComponent("Lone.md")
try "# Lone\n".write(to: lone, atomically: true, encoding: .utf8)
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    // A session and recent folders from before workspaces existed.
    defaults.set([["workspace": notes.path, "files": []], ["workspace": taxes.path]], forKey: "sessionWindows")
    defaults.set([lone.path, story.path, notes.path], forKey: "recentFiles")
    let store = WorkspaceGroupStore(defaults: defaults)
    check("first launch makes no workspace: local folders aren't swept into one",
          store.workspaces.isEmpty && store.current == nil && store.library.current == nil)
    check("first launch leaves the recent files alone", defaults.stringArray(forKey: "recentFiles") == [lone.path, story.path, notes.path])
    check("a fresh library is version 2", store.library.version == 2 && WorkspaceLibrary.currentVersion == 2)
    let again = WorkspaceGroupStore(defaults: defaults)
    check("a relaunch still has none", again.workspaces.isEmpty && again.current == nil)
}

// MARK: - Upgrading a version 1 library

/// Stores `library` as a version 1 library would have been saved.
func storeV1(_ groups: [WorkspaceGroup], current: UUID?, in defaults: UserDefaults) {
    let old = WorkspaceLibrary(version: 1, workspaces: groups, current: current)
    defaults.set(try! JSONEncoder().encode(old), forKey: WorkspaceGroupStore.defaultsKey)
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let auto = WorkspaceGroup(name: "Personal", symbol: "house", color: "blue",
                              repositories: [Repository(url: notes), Repository(url: taxes), Repository(url: story)])
    storeV1([auto], current: auto.id, in: defaults)
    defaults.set([lone.path, story.path], forKey: "recentFiles")
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v1 upgrade: the untouched auto-made Personal workspace is dissolved",
          store.workspaces.isEmpty && store.current == nil && store.library.version == 2)
    check("v1 upgrade: its folders stay reachable through the recent files, after the existing ones",
          defaults.stringArray(forKey: "recentFiles") == [lone.path, story.path, notes.path, taxes.path])
    check("v1 upgrade: no folder or file is touched", [notes, taxes, story, lone].allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    let again = WorkspaceGroupStore(defaults: defaults)
    check("v1 upgrade: runs once (the upgraded library is saved)", again.library == store.library
          && defaults.stringArray(forKey: "recentFiles")?.count == 4)
}
for (label, group) in [("renamed", WorkspaceGroup(name: "Home", symbol: "house", color: "blue", repositories: [Repository(url: notes)])),
                       ("recoloured", WorkspaceGroup(name: "Personal", symbol: "house", color: "green", repositories: [Repository(url: notes)])),
                       ("re-iconed", WorkspaceGroup(name: "Personal", symbol: "star", color: "blue", repositories: [Repository(url: notes)]))] {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    storeV1([group], current: group.id, in: defaults)
    defaults.set([lone.path], forKey: "recentFiles")
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v1 upgrade: a \(label) Personal workspace is kept as it is",
          store.workspaces == [group] && store.current?.id == group.id && store.library.version == 2
          && defaults.stringArray(forKey: "recentFiles") == [lone.path])
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let auto = WorkspaceGroup(name: "Personal", symbol: "house", color: "blue", repositories: [Repository(url: notes)])
    let film = WorkspaceGroup(name: "Starchild", symbol: "film", color: "orange", repositories: [Repository(url: story)])
    storeV1([auto, film], current: film.id, in: defaults)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v1 upgrade: a library with more than one workspace is kept, Personal too",
          store.workspaces == [auto, film] && store.current?.id == film.id && store.library.version == 2)
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let film = WorkspaceGroup(name: "Starchild", symbol: "film", color: "orange")
    storeV1([film], current: nil, in: defaults)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v1 upgrade: a kept library without a current one keeps opening its first (v1's meaning)", store.current?.id == film.id)
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let made = WorkspaceGroup(name: "Personal", symbol: "house", color: "blue", repositories: [Repository(url: notes)])
    defaults.set(try! JSONEncoder().encode(WorkspaceLibrary(workspaces: [made], current: made.id)), forKey: WorkspaceGroupStore.defaultsKey)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("v2: a Personal workspace the user made is never dissolved", store.workspaces == [made])
}
do {
    // A later version may add fields (a remote binding, say); this one
    // reads what it knows and keeps going.
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let id = UUID()
    let json = """
    {"version":2,"current":"\(id.uuidString)","workspaces":[{"id":"\(id.uuidString)","name":"Team","symbol":"star","color":"teal",
     "remote":{"provider":"example"},"repositories":[]}]}
    """
    defaults.set(Data(json.utf8), forKey: WorkspaceGroupStore.defaultsKey)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("unknown fields (a future remote binding) don't break loading", store.workspaces.map(\.name) == ["Team"] && store.current?.id == id)
}

// MARK: - Editing and persistence

let (defaults, suite) = scratchDefaults(); suites.append(suite)
let store = WorkspaceGroupStore(defaults: defaults)
let personal = store.addWorkspace(name: "Personal", symbol: "house", color: "blue")
check("a workspace is made only on request, and doesn't become current by itself", store.workspaces.count == 1 && store.current == nil)
settle()
var notified = 0
let observer = NotificationCenter.default.addObserver(forName: WorkspaceGroupStore.didChange, object: store, queue: nil) { _ in notified += 1 }
let starchild = store.addWorkspace(name: "  Starchild ", symbol: "film", color: "orange")
settle()
check("adding a workspace trims its name and notifies", starchild.name == "Starchild" && notified == 1)
check("workspace ids are unique and stable", starchild.id != personal.id && store.workspace(starchild.id)?.id == starchild.id)
let bible = store.addRepository(story, to: starchild.id)!
let production = store.addRepository(folder("Production"), to: starchild.id)!
let recruiting = store.addRepository(folder("Recruiting"), to: starchild.id)!
store.addRepository(notes, to: personal.id)
check("adding the same folder twice keeps one repository",
      store.addRepository(story, to: starchild.id)?.id == bible.id && store.workspace(starchild.id)!.repositories.count == 3)
check("a folder may belong to two workspaces, with its own id in each",
      store.addRepository(story, to: personal.id).map { $0.id != bible.id } == true)
store.removeRepository(store.workspace(personal.id)!.repositories.last!.id, from: personal.id)
store.moveRepository(recruiting.id, in: starchild.id, to: 0)
check("repositories reorder", store.workspace(starchild.id)!.repositories.map(\.id) == [recruiting.id, bible.id, production.id])
store.renameRepository(bible.id, in: starchild.id, to: "Bible")
check("a repository can carry its own name", store.workspace(starchild.id)!.repositories[1].displayName == "Bible")
store.renameRepository(bible.id, in: starchild.id, to: "  ")
check("a blank name falls back to the folder's", store.workspace(starchild.id)!.repositories[1].displayName == "Story Bible")
store.renameWorkspace(starchild.id, to: "")
check("a workspace keeps its name when renamed to nothing", store.workspace(starchild.id)?.name == "Starchild")
store.renameWorkspace(starchild.id, to: "Starchild Studio")
store.setAppearance(starchild.id, symbol: "sparkles", color: "teal")
check("rename and appearance apply", store.workspace(starchild.id).map { $0.name == "Starchild Studio" && $0.symbol == "sparkles" && $0.color == "teal" } == true)
store.moveWorkspace(starchild.id, to: 0)
check("workspaces reorder", store.workspaces.map(\.id) == [starchild.id, personal.id])
store.setCurrent(starchild.id)
check("the current workspace is remembered", store.current?.id == starchild.id)

let reloaded = WorkspaceGroupStore(defaults: defaults)
check("everything persists across a relaunch", reloaded.library == store.library)
let encoded = String(data: defaults.data(forKey: WorkspaceGroupStore.defaultsKey)!, encoding: .utf8)!
check("the saved library is versioned JSON with stable ids",
      encoded.contains("\"version\":2") && encoded.contains(starchild.id.uuidString) && encoded.contains(bible.id.uuidString))

// MARK: - Lookup

let scene = story.appendingPathComponent("Act One/Scene.md")
let sceneOwner = store.workspace(starchild.id)!.repository(containing: scene)
check("a file belongs to the repository containing it", sceneOwner?.id == bible.id)
check("a sibling folder with a longer name is not inside it",
      store.workspace(starchild.id)!.repository(containing: fixture.appendingPathComponent("Story Bible Archive/x.md")) == nil)
let nested = store.addRepository(story.appendingPathComponent("Act One"), to: starchild.id)!
check("nested repositories: the deepest wins", store.workspace(starchild.id)!.repository(containing: scene)?.id == nested.id)
store.removeRepository(nested.id, from: starchild.id)
check("workspaces containing a file", store.workspaces(containing: scene).map(\.id) == [starchild.id]
      && store.workspaces(containing: notes.appendingPathComponent("a.md")).map(\.id) == [personal.id])

// MARK: - Moved, renamed and missing folders

let renamed = fixture.appendingPathComponent("Production (2027)")
try FileManager.default.moveItem(at: fixture.appendingPathComponent("Production"), to: renamed)
let productionNow = store.workspace(starchild.id)!.repositories.first { $0.id == production.id }!
let found = store.resolve(productionNow)
check("a renamed folder is found through its bookmark", found?.resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path)
settle()
check("its new path is remembered", store.workspace(starchild.id)!.repositories.first { $0.id == production.id }?.url
      .resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path)
let moved = folder("Archive").appendingPathComponent("Production (2027)")
try FileManager.default.moveItem(at: renamed, to: moved)
check("a moved folder is found too", store.resolve(store.workspace(starchild.id)!.repositories.first { $0.id == production.id }!)?
      .resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path)
try FileManager.default.removeItem(at: fixture.appendingPathComponent("Recruiting"))
let missing = store.workspace(starchild.id)!.repositories.first { $0.id == recruiting.id }!
check("a deleted folder is missing, not an error", store.resolve(missing) == nil)
check("a missing repository stays listed until removed", store.workspace(starchild.id)!.repositories.contains { $0.id == recruiting.id })
let replacement = folder("Recruiting 2")
store.relocateRepository(recruiting.id, in: starchild.id, to: replacement)
check("a missing repository can be located again, keeping its id",
      store.resolve(store.workspace(starchild.id)!.repositories.first { $0.id == recruiting.id }!)?.path == replacement.path)
check("no bookmark and no folder: missing", store.resolve(Repository(url: fixture.appendingPathComponent("Never"))) == nil)

// MARK: - Removing

store.removeWorkspace(starchild.id)
check("removing the current workspace forgets it; new windows open Local",
      store.workspaces.map(\.id) == [personal.id] && store.current == nil)
check("removing never touches the folders", FileManager.default.fileExists(atPath: story.path)
      && FileManager.default.fileExists(atPath: moved.path))
store.setCurrent(personal.id)
store.setCurrent(UUID())
check("an unknown current id is ignored", store.current?.id == personal.id)
store.setCurrent(nil)
check("Local can be made current", store.current == nil && store.library.current == nil)
store.removeWorkspace(personal.id)
check("the last workspace can be removed too: only Local is left", store.workspaces.isEmpty && store.current == nil)
check("an empty library persists as empty (no Personal comes back)", WorkspaceGroupStore(defaults: defaults).workspaces.isEmpty)
NotificationCenter.default.removeObserver(observer)

print(failures == 0 ? "All workspace group tests passed" : "\(failures) workspace group test(s) failed")
exit(failures == 0 ? 0 : 1)
