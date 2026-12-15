import Foundation

// Workspaces end to end, in the built app (`make test-workspaces`): two
// workspaces over temporary folders, switching, sidebar and Quick Open
// scoping, and the restore on relaunch; a folder opening Local (no
// workspace gains it) and its restore; the version 1 → 2 upgrade, which
// dissolves an untouched auto-made "Personal" and keeps any other library,
// each in its own profile. Every launch is a background
// test-mode instance with a temporary HOME and preferences home, sharing
// one `CATALOG_TEST_PROFILE` so the second launch sees what the first saved.
//
//   .build/tests/workspaces-app-test [--app dist/Catalog.app] [--snapshots folder] [--keep]
//
// `--snapshots folder` also captures the switcher popover (Local and two
// workspaces) in the light and dark themes (`switcher-light.png`,
// `switcher-light-child1.png`, …) and a Local window with no workspaces
// (`local-window.png`).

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
func repository(_ name: String, _ files: [String]) throws -> URL {
    let url = root.appendingPathComponent("folders/\(name)")
    for file in files {
        let path = url.appendingPathComponent(file)
        try manager.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "# \(path.deletingPathExtension().lastPathComponent)\n\nFixture note.\n".write(to: path, atomically: true, encoding: .utf8)
    }
    return url
}
let legal = try repository("Legal", ["Will.md", "Notes.md"])
let fitness = try repository("Fitness", ["Plan.md", "Runs/Week 1.md"])
let bible = try repository("Story Bible", ["Characters/Hero.md", "Notes.md"])
let production = try repository("Production", ["Schedule.md"])
let fixture = root.appendingPathComponent("workspaces.json")
let fixtureJSON: [[String: Any]] = [
    ["name": "Personal", "symbol": "house", "color": "blue", "repositories": [legal.path, fitness.path]],
    ["name": "Starchild", "symbol": "film", "color": "orange", "repositories": [bible.path, production.path]],
]
try JSONSerialization.data(withJSONObject: fixtureJSON).write(to: fixture)
let profile = "workspaces-\(UUID().uuidString)"

let taxes = try repository("Taxes", ["Return.md"])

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

// 1. Two workspaces from a fixture; open a Personal folder, switch to Starchild.
let first = root.appendingPathComponent("first.json")
check("first launch runs and quits", launch(["--workspace-fixture", fixture.path, legal.path, "--switch-workspace", "Starchild",
                                             "--quick-open", "Notes", "--workspaces-dump", first.path, "--workspaces-dump-delay", "3",
                                             "--quit-after", "5"]))
let one = dump(first)
let oneWindow = firstWindow(one)
check("fixture: two workspaces with their repositories",
      (one["workspaces"] as? [[String: Any]])?.map { $0["name"] as? String ?? "" } == ["Personal", "Starchild"])
check("switch: the window shows Starchild", oneWindow["workspace"] as? String == "Starchild" && one["current"] as? String == "Starchild")
check("switch: the sidebar lists only Starchild's repositories", oneWindow["sidebar"] as? [String] == ["Story Bible", "Production"])
check("switch: works in Starchild's first repository", real(oneWindow["activeRepository"]) == bible.path)
check("quick open: scoped to Starchild", results(oneWindow) == ["Story Bible/Notes.md"] && oneWindow["quickOpenVisible"] as? Bool == true)
let summary = oneWindow["agentWorkspace"] as? String ?? ""
check("agents: the context names Starchild's repositories only",
      summary.contains("Workspace: Starchild") && summary.contains(production.path) && !summary.contains(legal.path))

// 2. Relaunch with nothing on the command line: the session comes back.
let second = root.appendingPathComponent("second.json")
check("relaunch runs and quits", launch(["--quick-open", "Plan", "--workspaces-dump", second.path, "--workspaces-dump-delay", "3", "--quit-after", "5"]))
let two = dump(second)
let twoWindow = firstWindow(two)
check("relaunch: workspaces persist", (two["workspaces"] as? [[String: Any]])?.count == 2)
check("relaunch: the window remembers its workspace", twoWindow["workspace"] as? String == "Starchild"
      && twoWindow["sidebar"] as? [String] == ["Story Bible", "Production"])
check("relaunch: and its repository", real(twoWindow["activeRepository"]) == bible.path)
check("relaunch: Quick Open stays scoped (Personal's Plan isn't offered)", results(twoWindow).isEmpty)

// 3. Switch back to Personal in a third launch.
let third = root.appendingPathComponent("third.json")
check("third launch runs and quits", launch(["--switch-workspace", "Personal", "--quick-open", "Plan", "--workspaces-dump", third.path,
                                             "--workspaces-dump-delay", "3", "--quit-after", "5"]))
let threeWindow = firstWindow(dump(third))
check("switch back: Personal's repositories, working in its first",
      threeWindow["sidebar"] as? [String] == ["Legal", "Fitness"] && real(threeWindow["activeRepository"]) == legal.path)
check("switch back: Quick Open finds Personal's files", results(threeWindow) == ["Fitness/Plan.md"])

// 4. A folder on the command line that no workspace holds opens Local,
//    leaving every workspace as it was.
let before = (dump(third)["workspaces"] as? [[String: Any]]).map { $0.map { ($0["repositories"] as? [Any])?.count ?? -1 } }
let fourth = root.appendingPathComponent("fourth.json")
check("local launch runs and quits", launch([taxes.path, "--quick-open", "Return", "--workspaces-dump", fourth.path,
                                            "--workspaces-dump-delay", "3", "--quit-after", "5"]))
let four = dump(fourth)
let fourWindow = firstWindow(four)
check("local: a new folder opens Local, in no workspace", fourWindow["workspace"] as? String == "Local"
      && real(fourWindow["localFolder"]) == taxes.path && real(fourWindow["activeRepository"]) == taxes.path)
let fourPaths = (four["workspaces"] as? [[String: Any]] ?? []).flatMap { ($0["repositories"] as? [[String: Any]] ?? []).compactMap { real($0["path"]) } }
check("local: no workspace gained it", (four["workspaces"] as? [[String: Any]]).map { $0.map { ($0["repositories"] as? [Any])?.count ?? -1 } } == before
      && !fourPaths.isEmpty && !fourPaths.contains(taxes.path))
check("local: the sidebar shows the folder, the switcher reads Local", fourWindow["sidebar"] as? [String] == ["Taxes"]
      && fourWindow["switcherShown"] as? Bool == true)
check("local: Quick Open searches the folder", results(fourWindow) == ["Taxes/Return.md"])
check("local: agents hear of no workspace", fourWindow["agentWorkspace"] is NSNull)
check("local: Local becomes where new windows open", four["current"] as? String == "Local")

// 5. Relaunch: the Local window comes back on its folder.
let fifth = root.appendingPathComponent("fifth.json")
check("local relaunch runs and quits", launch(["--quick-open", "Return", "--workspaces-dump", fifth.path, "--workspaces-dump-delay", "3", "--quit-after", "5"]))
let fiveWindow = firstWindow(dump(fifth))
check("local relaunch: the window restores Local on its folder", fiveWindow["workspace"] as? String == "Local"
      && real(fiveWindow["localFolder"]) == taxes.path && fiveWindow["sidebar"] as? [String] == ["Taxes"])
check("local relaunch: Quick Open still searches it", results(fiveWindow) == ["Taxes/Return.md"])

// 6. Upgrading a version 1 library (its own profile). The untouched
//    auto-made "Personal" is dissolved: the window restores Local on the
//    folder it had active, and the other folder stays in Open Recent.
let upgradeProfile = "workspaces-upgrade-\(UUID().uuidString)"
let autoFixture = root.appendingPathComponent("auto.json")
try JSONSerialization.data(withJSONObject: [["name": "Personal", "symbol": "house", "color": "blue",
                                              "repositories": [legal.path, fitness.path]]]).write(to: autoFixture)
let v1 = root.appendingPathComponent("v1.json")
check("v1 launch runs and quits", launch(["--workspace-fixture", autoFixture.path, fitness.path, "--workspaces-dump", v1.path,
                                         "--workspaces-dump-delay", "2", "--quit-after", "3.5"], profile: upgradeProfile))
check("v1: the window shows Personal, working in Fitness", firstWindow(dump(v1))["workspace"] as? String == "Personal"
      && real(firstWindow(dump(v1))["activeRepository"]) == fitness.path)
let upgraded = root.appendingPathComponent("upgraded.json")
check("upgrade launch runs and quits", launch(["--workspace-library-version", "1", "--workspaces-dump", upgraded.path,
                                              "--workspaces-dump-delay", "3", "--quit-after", "5"], profile: upgradeProfile))
let up = dump(upgraded)
let upWindow = firstWindow(up)
check("upgrade: the auto-made Personal workspace is gone", (up["workspaces"] as? [Any])?.isEmpty == true && up["version"] as? Int == 2
      && up["current"] as? String == "Local")
check("upgrade: its window restores Local on the folder it had active", upWindow["workspace"] as? String == "Local"
      && real(upWindow["localFolder"]) == fitness.path && upWindow["sidebar"] as? [String] == ["Fitness"])
check("upgrade: with no workspaces the switcher is hidden", upWindow["switcherShown"] as? Bool == false)
check("upgrade: its other folder stays in the recent files", ((up["recentFiles"] as? [String]) ?? []).compactMap(real).contains(legal.path))
check("upgrade: no folder was touched", manager.fileExists(atPath: legal.appendingPathComponent("Will.md").path)
      && manager.fileExists(atPath: fitness.appendingPathComponent("Plan.md").path))

// 7. A version 1 library the user shaped is kept, and so is its window's workspace.
let keptProfile = "workspaces-kept-\(UUID().uuidString)"
let homeFixture = root.appendingPathComponent("home.json")
try JSONSerialization.data(withJSONObject: [["name": "Home", "symbol": "house", "color": "blue", "repositories": [legal.path]]]).write(to: homeFixture)
check("kept v1 launch runs and quits", launch(["--workspace-fixture", homeFixture.path, legal.path, "--quit-after", "3"], profile: keptProfile))
let kept = root.appendingPathComponent("kept.json")
check("kept upgrade launch runs and quits", launch(["--workspace-library-version", "1", "--workspaces-dump", kept.path,
                                                   "--workspaces-dump-delay", "3", "--quit-after", "5"], profile: keptProfile))
let keptDump = dump(kept)
check("upgrade: a renamed workspace is kept, with its window", (keptDump["workspaces"] as? [[String: Any]])?.map { $0["name"] as? String } == ["Home"]
      && firstWindow(keptDump)["workspace"] as? String == "Home" && real(firstWindow(keptDump)["activeRepository"]) == legal.path)

// Snapshots: the switcher (Local and two workspaces) in light and dark,
// and a Local window with no workspaces at all.
if let folder = value("--snapshots") {
    try? manager.createDirectory(atPath: folder, withIntermediateDirectories: true)
    for theme in ["light", "dark"] {
        let shot = URL(fileURLWithPath: folder).appendingPathComponent("switcher-\(theme).png").path
        _ = launch(["--theme", theme, "--workspace-switcher", "--frame", "80,80,900,600", "--snapshot", shot, "--snapshot-delay", "2.5",
                    "--quit-after", "4.5"])
        let popover = (shot as NSString).deletingPathExtension + "-child1.png"
        check("snapshot: the \(theme) switcher was captured", manager.fileExists(atPath: shot) && manager.fileExists(atPath: popover))
    }
    let localShot = URL(fileURLWithPath: folder).appendingPathComponent("local-window.png").path
    _ = launch([fitness.path, fitness.appendingPathComponent("Plan.md").path, "--theme", "light", "--frame", "80,80,900,600", "--snapshot", localShot,
                "--snapshot-delay", "2.5", "--quit-after", "4.5"], profile: upgradeProfile)
    check("snapshot: the Local window was captured", manager.fileExists(atPath: localShot))
}

if args.contains("--keep") { print("Kept \(root.path)") } else { try? manager.removeItem(at: root) }
// The preferences daemon may keep the profile's test suite in the real
// preferences folder despite CFFIXED_USER_HOME: drop that test-only domain.
for name in [profile, upgradeProfile, keptProfile] {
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
