import AppKit

/// Test-mode flags for checking workspaces in a running instance (see
/// docs/workspaces.md and `make test-workspaces`):
///
/// - `--workspace-fixture file.json` replaces the workspaces before any
///   window opens: `[{"name", "symbol"?, "color"?, "root": path}]` (or the
///   older `"repositories": [path]` with one path), the first current.
/// - `--workspace-library-json file.json` stores that JSON as the saved
///   library before it loads (an older version's, say), so the launch
///   exercises the upgrade from it against the saved session.
/// - `--switch-workspace "Name"` switches the key window to that workspace
///   (`Local` for none).
/// - `--workspace-switcher` opens the sidebar's switcher popover
///   (snapshots save it as `path-child1.png`).
/// - `--quick-open "query"` opens Quick Open with the query typed.
/// - `--workspaces-dump file.json` writes the workspaces and each window's
///   workspace (or Local), folder, agent folder, sidebar rows, Quick Open
///   results and agent context line, `--workspaces-dump-delay` seconds in (default 2.5)
///   and again when the app quits.
/// - `--quit-after seconds` quits normally (saving the session), so a second
///   launch with the same `CATALOG_TEST_PROFILE` can check the restore.
@MainActor
enum WorkspaceScripting {
    static let valueFlags: Set<String> = ["--workspace-fixture", "--switch-workspace", "--quick-open",
                                          "--workspaces-dump", "--workspaces-dump-delay", "--quit-after",
                                          "--workspace-library-json"]

    private static func value(_ flag: String, in args: [String]) -> String? {
        guard let index = args.firstIndex(of: flag), args.indices.contains(index + 1) else { return nil }
        return args[index + 1]
    }

    /// Before any window exists. Outside test mode it only loads the store,
    /// so the first-launch migration reads the previous session untouched.
    static func prepare(_ args: [String]) {
        if AppState.isTesting, let path = value("--workspace-library-json", in: args),
           let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
            AppState.defaults.set(data, forKey: WorkspaceGroupStore.defaultsKey)
        }
        if AppState.isTesting, let path = value("--workspace-fixture", in: args) {
            WorkspaceGroupStore.shared.loadFixture(URL(fileURLWithPath: path))
        } else {
            _ = WorkspaceGroupStore.shared
        }
    }

    private static var dumpPath: String?
    private static var quickOpenQuery: String?
    private static var controllers: () -> [EditorWindowController] = { [] }

    static func run(_ args: [String], key: @escaping () -> EditorWindowController?,
                    all: @escaping () -> [EditorWindowController]) {
        guard AppState.isTesting else { return }
        controllers = all
        if let name = value("--switch-workspace", in: args) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                if name == LocalMode.name { key()?.switchWorkspace(to: nil); return }
                guard let id = WorkspaceGroupStore.shared.workspaces.first(where: { $0.name == name })?.id else { return }
                key()?.switchWorkspace(to: id)
            }
        }
        if args.contains("--workspace-switcher") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                guard let controller = key() else { return }
                if controller.sidebarCollapsed { controller.sidebar.onToggleSidebar?() }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    controller.showWorkspaceSwitcher(from: controller.sidebar.switcher)
                }
            }
        }
        if let query = value("--quick-open", in: args) {
            quickOpenQuery = query
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { key()?.showQuickOpen(query: query) }
        }
        if let path = value("--workspaces-dump", in: args) {
            dumpPath = path
            let delay = Double(value("--workspaces-dump-delay", in: args) ?? "") ?? 2.5
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { dump() }
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { dump() }
            }
        }
        if let seconds = value("--quit-after", in: args).flatMap(Double.init) {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { NSApp.terminate(nil) }
        }
    }

    static func dump() {
        guard let dumpPath else { return }
        let store = WorkspaceGroupStore.shared
        let workspaces: [[String: Any]] = store.workspaces.map { group in
            ["id": group.id.uuidString, "name": group.name, "symbol": group.symbol, "color": group.color,
             "root": group.root, "missing": store.resolve(group) == nil]
        }
        let windows: [[String: Any]] = controllers().map { controller in
            var entry: [String: Any] = [
                "workspace": controller.space?.name ?? LocalMode.name,
                "localFolder": controller.localFolder?.path ?? NSNull(),
                "switcherShown": controller.sidebar.showsSwitcher,
                "folder": controller.workspace?.root.path ?? NSNull(),
                "agentFolder": controller.agentFolder?.path ?? NSNull(),
                "sidebar": controller.sidebar.listedRepositories.map { $0.missing ? $0.name + " (missing)" : $0.name },
                "tabs": controller.documents.compactMap { $0.url?.path },
                "agentWorkspace": controller.agentWorkspaceSummary() ?? NSNull(),
                "quickOpenVisible": controller.loadedQuickOpenPanel?.isVisible == true,
            ]
            if let query = quickOpenQuery {
                entry["quickOpen"] = ["query": query, "results": controller.quickOpenResults(query).map { $0.repository + "/" + $0.relativePath }]
            }
            return entry
        }
        let object: [String: Any] = ["workspaces": workspaces, "current": store.current?.name ?? LocalMode.name,
                                     "version": store.library.version, "windows": windows,
                                     "recentFiles": AppState.defaults.stringArray(forKey: "recentFiles") ?? []]
        if let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: dumpPath))
        }
    }
}
