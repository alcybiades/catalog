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

// MARK: - Migration

let notes = folder("Notes"), taxes = folder("Taxes"), story = folder("Story Bible")
let lone = fixture.appendingPathComponent("Lone.md")
try "# Lone\n".write(to: lone, atomically: true, encoding: .utf8)
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    defaults.set([["workspace": notes.path, "files": []], ["workspace": ""], ["workspace": taxes.path],
                  ["workspace": fixture.appendingPathComponent("Gone").path]], forKey: "sessionWindows")
    defaults.set([lone.path, story.path, notes.path], forKey: "recentFiles")
    let store = WorkspaceGroupStore(defaults: defaults)
    check("first launch makes one Personal workspace", store.workspaces.count == 1 && store.workspaces[0].name == "Personal")
    check("open folders, then recent folders, become its repositories in order",
          store.workspaces[0].repositories.map(\.path) == [notes.path, taxes.path, story.path])
    check("recent files and vanished folders are not repositories",
          !store.workspaces[0].repositories.contains { $0.path == lone.path || $0.path.hasSuffix("/Gone") })
    check("the migrated workspace is current", store.current.id == store.workspaces[0].id)
    let again = WorkspaceGroupStore(defaults: defaults)
    check("migration runs once: a relaunch reads the saved library", again.library == store.library)
}
do {
    let (defaults, suite) = scratchDefaults(); suites.append(suite)
    let store = WorkspaceGroupStore(defaults: defaults)
    check("a fresh install starts with an empty Personal workspace",
          store.workspaces.count == 1 && store.workspaces[0].repositories.isEmpty)
}

// MARK: - Editing and persistence

let (defaults, suite) = scratchDefaults(); suites.append(suite)
let store = WorkspaceGroupStore(defaults: defaults)
let personal = store.workspaces[0]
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
check("the current workspace is remembered", store.current.id == starchild.id)

let reloaded = WorkspaceGroupStore(defaults: defaults)
check("everything persists across a relaunch", reloaded.library == store.library)
let encoded = String(data: defaults.data(forKey: WorkspaceGroupStore.defaultsKey)!, encoding: .utf8)!
check("the saved library is versioned JSON with stable ids",
      encoded.contains("\"version\":1") && encoded.contains(starchild.id.uuidString) && encoded.contains(bible.id.uuidString))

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
check("removing a workspace forgets it and moves current to another",
      store.workspaces.map(\.id) == [personal.id] && store.current.id == personal.id)
check("removing never touches the folders", FileManager.default.fileExists(atPath: story.path)
      && FileManager.default.fileExists(atPath: moved.path))
store.removeWorkspace(personal.id)
check("the last workspace can't be removed", store.workspaces.map(\.id) == [personal.id])
store.setCurrent(UUID())
check("an unknown current id is ignored", store.current.id == personal.id)
NotificationCenter.default.removeObserver(observer)

print(failures == 0 ? "All workspace group tests passed" : "\(failures) workspace group test(s) failed")
exit(failures == 0 ? 0 : 1)
