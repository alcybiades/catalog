import Foundation

// Workspaces end to end, in the built app (`make test-workspaces`): two
// workspaces (one root folder each) over temporary folders, switching,
// sidebar and Quick Open scoping and the restore on relaunch; a folder in
// no workspace opening Local (no workspace changes) and its restore; a file
// inside a root bringing the window into that workspace; the version 2 → 3
// upgrade against a saved session, in its own profile. Every launch is a
// background test-mode instance with a temporary HOME and preferences
// home, sharing one `CATALOG_TEST_PROFILE` so the next launch sees what the
// previous one saved.
//
//   .build/tests/workspaces-app-test [--app dist/Catalog.app] [--snapshots folder] [--keep]
//
// `--snapshots folder` also captures, in the light and dark themes, the
// switcher popover (Local and two workspaces: `switcher-light.png`,
// `switcher-light-child1.png`, …) and a workspace window
// (`workspace-light.png`, …).

setbuf(stdout, nil)
var failures = 0
func check(_ name: String, _ condition: Bool) {
    if condition { print("PASS \(name)") } else { failures += 1; print("FAIL \(name)") }
}
let args = Array(CommandLine.arguments.dropFirst())
func value(_ flag: String) -> String? {
    guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
    return args[index + 1]
}
let app = URL(fileURLWithPath: value("--app") ?? "dist/Catalog.app")
let binary = app.appendingPathComponent("Contents/MacOS/Catalog")
guard FileManager.default.isExecutableFile(atPath: binary.path) else {
    print("FAIL no app at \(app.path) (run make app)"); exit(1)
}

let manager = FileManager.default
let root = manager.temporaryDirectory.appendingPathComponent("catalog-workspaces-\(UUID().uuidString)").resolvingSymlinksInPath()
let home = root.appendingPathComponent("home")
try manager.createDirectory(at: home.appendingPathComponent("Documents"), withIntermediateDirectories: true)
func folder(_ name: String, _ files: [String]) throws -> URL {
    let url = root.appendingPathComponent("folders/\(name)")
    for file in files {
        let path = url.appendingPathComponent(file)
        try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# \(path.deletingPathExtension().lastPathComponent)\n\nFixture note.\n".write(to: path, atomically: true, encoding: .utf8)
    }
    return url
}
let legal = try folder("Legal", ["Will.md", "Notes.md"])
let fitness = try folder("Fitness", ["Plan.md", "Runs/Week 1.md"])
let bible = try folder("Story Bible", ["Characters/Hero.md", "Notes.md", "Production/Schedule.md"])
let taxes = try folder("Taxes", ["Return.md"])
let fixture = root.appendingPathComponent("workspaces.json")
try JSONSerialization.data(withJSONObject: [
    ["name": "Personal", "symbol": "house", "color": "blue", "root": legal.path],
    ["name": "Starchild", "symbol": "film", "color": "orange", "root": bible.path],
]).write(to: fixture)
let profile = "workspaces-\(UUID().uuidString)"

/// Runs one test-mode instance to completion (it quits itself).
func launch(_ arguments: [String], profile: String = profile, timeout: TimeInterval = 40) -> Bool {
    let process = Process()
    process.executableURL = binary
    process.arguments = ["--test-mode"] + arguments
    var environment = ProcessInfo.processInfo.environment
    environment["CATALOG_TEST_MODE"] = "1"
    environment["CATALOG_TEST_PROFILE"] = profile
    environment["HOME"] = home.path
    // Preferences (the test profile's suite) live in the temporary home too.
    environment["CFFIXED_USER_HOME"] = home.path
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { print("FAIL launch: \(error)"); return false }
    let deadline = Date().addingTimeInterval(timeout)
    while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.2) }
    if process.isRunning { process.terminate(); print("FAIL instance timed out"); return false }
    return true
}
func dump(_ url: URL) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any] ?? [:]
}
func firstWindow(_ dump: [String: Any]) -> [String: Any] { (dump["windows"] as? [[String: Any]])?.first ?? [:] }
func results(_ window: [String: Any]) -> [String] { (window["quickOpen"] as? [String: Any])?["results"] as? [String] ?? [] }
func real(_ path: Any?) -> String? { (path as? String).map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }
func roots(_ dump: [String: Any]) -> [String] { (dump["workspaces"] as? [[String: Any]] ?? []).compactMap { real($0["root"]) } }
func run(_ name: String, _ arguments: [String], profile: String = profile) -> [String: Any] {
    let out = root.appendingPathComponent("\(name).json")
    check("\(name) launch runs and quits", launch(arguments + ["--workspaces-dump", out.path, "--workspaces-dump-delay", "3", "--quit-after", "5"],
                                                  profile: profile))
    return dump(out)
}

// 1. Two workspaces from a fixture; open Personal's root, switch to Starchild.
let one = run("first", ["--workspace-fixture", fixture.path, legal.path, "--switch-workspace", "Starchild", "--quick-open", "Notes"])
let oneWindow = firstWindow(one)
check("fixture: two workspaces, one root each", (one["workspaces"] as? [[String: Any]])?.map { $0["name"] as? String ?? "" } == ["Personal", "Starchild"]
      && roots(one) == [legal.path, bible.path] && one["version"] as? Int == 3)
check("switch: the window shows Starchild", oneWindow["workspace"] as? String == "Starchild" && one["current"] as? String == "Starchild")
check("switch: the sidebar shows Starchild's root", oneWindow["sidebar"] as? [String] == ["Story Bible"] && real(oneWindow["folder"]) == bible.path)
check("quick open: scoped to the root", results(oneWindow) == ["Story Bible/Notes.md"] && oneWindow["quickOpenVisible"] as? Bool == true)
let summary = oneWindow["agentWorkspace"] as? String ?? ""
check("agents: the context names Starchild and its root only", summary.contains("Workspace: Starchild") && summary.contains(bible.path)
      && !summary.contains(legal.path) && real(oneWindow["agentFolder"]) == bible.path)

// 2. Relaunch with nothing on the command line: the session comes back.
let twoWindow = firstWindow(run("relaunch", ["--quick-open", "Will"]))
check("relaunch: the window remembers its workspace and root", twoWindow["workspace"] as? String == "Starchild"
      && twoWindow["sidebar"] as? [String] == ["Story Bible"] && real(twoWindow["folder"]) == bible.path)
check("relaunch: Quick Open stays scoped (Personal's Will isn't offered)", results(twoWindow).isEmpty)

// 3. Switch to Personal.
let threeWindow = firstWindow(run("third", ["--switch-workspace", "Personal", "--quick-open", "Will"]))
check("switch back: Personal's root", threeWindow["sidebar"] as? [String] == ["Legal"] && real(threeWindow["folder"]) == legal.path)
check("switch back: Quick Open finds Personal's files", results(threeWindow) == ["Legal/Will.md"])

// 4. A folder in no workspace opens Local; no workspace changes.
let four = run("local", [taxes.path, "--quick-open", "Return"])
let fourWindow = firstWindow(four)
check("local: a folder in no workspace opens Local", fourWindow["workspace"] as? String == "Local"
      && real(fourWindow["localFolder"]) == taxes.path && real(fourWindow["folder"]) == taxes.path)
check("local: no workspace changed", roots(four) == [legal.path, bible.path])
check("local: the sidebar shows the folder, the switcher reads Local", fourWindow["sidebar"] as? [String] == ["Taxes"]
      && fourWindow["switcherShown"] as? Bool == true)
check("local: Quick Open searches the folder", results(fourWindow) == ["Taxes/Return.md"])
check("local: agents hear of no workspace", fourWindow["agentWorkspace"] is NSNull)

// 5. Relaunch: the Local window comes back on its folder.
let fiveWindow = firstWindow(run("local-relaunch", ["--quick-open", "Return"]))
check("local relaunch: the window restores Local on its folder", fiveWindow["workspace"] as? String == "Local"
      && real(fiveWindow["localFolder"]) == taxes.path && fiveWindow["sidebar"] as? [String] == ["Taxes"])

// 6. A file inside a root brings the window into that workspace.
let hero = bible.appendingPathComponent("Characters/Hero.md")
let sixWindow = firstWindow(run("file", [hero.path]))
check("open: a file inside a root switches the window to its workspace", sixWindow["workspace"] as? String == "Starchild"
      && real(sixWindow["folder"]) == bible.path && (sixWindow["tabs"] as? [String])?.compactMap(real) == [hero.path])

// 7. Upgrading a version 2 library against a saved session (own profile).
//    The window showed a workspace of two folders, which can't become one
//    root: it is dissolved and the window restores Local on its folder.
//    A workspace with one folder is kept, rooted there.
let upgradeProfile = "workspaces-upgrade-\(UUID().uuidString)"
let filmFixture = root.appendingPathComponent("film.json")
try JSONSerialization.data(withJSONObject: [["name": "Film", "symbol": "film", "color": "orange", "root": bible.path]]).write(to: filmFixture)
let before = run("v2-session", ["--workspace-fixture", filmFixture.path, bible.path], profile: upgradeProfile)
let filmID = (before["workspaces"] as? [[String: Any]])?.first?["id"] as? String ?? ""
check("v2: the window shows the workspace, working in its folder", firstWindow(before)["workspace"] as? String == "Film" && !filmID.isEmpty)
let keptID = UUID().uuidString
let legacy: [String: Any] = ["version": 2, "current": filmID, "workspaces": [
    ["id": filmID, "name": "Film", "symbol": "film", "color": "orange",
     "repositories": [["id": UUID().uuidString, "path": bible.path], ["id": UUID().uuidString, "path": fitness.path]]],
    ["id": keptID, "name": "Paperwork", "symbol": "briefcase", "color": "gray",
     "repositories": [["id": UUID().uuidString, "path": legal.path]]],
]]
let legacyFile = root.appendingPathComponent("v2.json")
try JSONSerialization.data(withJSONObject: legacy).write(to: legacyFile)
let up = run("upgrade", ["--workspace-library-json", legacyFile.path], profile: upgradeProfile)
let upWindow = firstWindow(up)
let upWorkspaces = up["workspaces"] as? [[String: Any]] ?? []
check("upgrade: a one-folder workspace is kept, rooted there, same id", upWorkspaces.count == 1 && upWorkspaces.first?["id"] as? String == keptID
      && upWorkspaces.first?["name"] as? String == "Paperwork" && roots(up) == [legal.path] && up["version"] as? Int == 3)
check("upgrade: the two-folder workspace's window restores Local on its folder", upWindow["workspace"] as? String == "Local"
      && real(upWindow["localFolder"]) == bible.path && up["current"] as? String == "Local")
check("upgrade: its folders join the recent files", Set(((up["recentFiles"] as? [String]) ?? []).compactMap(real)).isSuperset(of: [bible.path, fitness.path]))
check("upgrade: no folder was touched", manager.fileExists(atPath: hero.path) && manager.fileExists(atPath: fitness.appendingPathComponent("Plan.md").path))

// Snapshots in light and dark: the switcher (Local and two workspaces) and
// a workspace window.
if let shots = value("--snapshots") {
    try? manager.createDirectory(atPath: shots, withIntermediateDirectories: true)
    for theme in ["light", "dark"] {
        let shot = URL(fileURLWithPath: shots).appendingPathComponent("switcher-\(theme).png").path
        _ = launch(["--theme", theme, "--switch-workspace", "Local", "--workspace-switcher", "--frame", "80,80,900,600",
                    "--snapshot", shot, "--snapshot-delay", "2.5", "--quit-after", "4.5"])
        let popover = (shot as NSString).deletingPathExtension + "-child1.png"
        check("snapshot: the \(theme) switcher was captured", manager.fileExists(atPath: shot) && manager.fileExists(atPath: popover))
        let window = URL(fileURLWithPath: shots).appendingPathComponent("workspace-\(theme).png").path
        _ = launch([bible.path, bible.appendingPathComponent("Characters/Hero.md").path, "--theme", theme, "--frame", "80,80,900,600",
                    "--snapshot", window, "--snapshot-delay", "2.5", "--quit-after", "4.5"])
        check("snapshot: the \(theme) workspace window was captured", manager.fileExists(atPath: window))
    }
}

if args.contains("--keep") { print("Kept \(root.path)") } else { try? manager.removeItem(at: root) }
// The preferences daemon may keep the profile's test suite in the real
// preferences folder despite CFFIXED_USER_HOME: drop those test-only domains.
for name in [profile, upgradeProfile] {
    let cleanup = Process()
    cleanup.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
    cleanup.arguments = ["delete", "com.grant.catalog.tests.\(name)"]
    cleanup.standardOutput = FileHandle.nullDevice
    cleanup.standardError = FileHandle.nullDevice
    if (try? cleanup.run()) != nil { cleanup.waitUntilExit() }
    let realPreferences = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Preferences/com.grant.catalog.tests.\(name).plist")
    try? manager.removeItem(at: realPreferences)
}
print(failures == 0 ? "ALL WORKSPACE APP TESTS PASS" : "\(failures) FAILURES")
exit(failures == 0 ? 0 : 1)
