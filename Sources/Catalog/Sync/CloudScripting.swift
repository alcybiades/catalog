import AppKit

/// Drives the Catalog Cloud window in a test-mode instance (docs/sync.md):
/// `--cloud-script file` runs its lines in order.
///
///     sign-in | sign-out | home | open | switcher | source | create-organization | create-workspace
///     organization <name> | name <workspace name> | folder <path> | new-folder <parent path>
///     download <workspace name>|<parent path> | confirm-deletions | undo-deletions
///     until <page> | until-status <text> | until-offline | until-online | wait <seconds> | shot <path.png> | log <path>
@MainActor
enum CloudScripting {
    static let valueFlags: Set<String> = ["--cloud-script"]

    static func run(_ args: [String]) {
        guard AppState.isTesting, let index = args.firstIndex(of: "--cloud-script"), args.indices.contains(index + 1),
              let script = try? String(contentsOfFile: args[index + 1], encoding: .utf8) else { return }
        CloudWindow.show()
        Task {
            for line in script.split(separator: "\n") {
                let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
                await perform(parts[0], parts.count > 1 ? parts[1] : "")
            }
        }
    }

    private static func perform(_ command: String, _ value: String) async {
        let flow = CloudWindow.flow, store = CloudStore.shared
        func until(_ condition: () -> Bool) async {
            for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(100)) }
            if !condition() { print("cloud script: gave up on \(command) \(value) at \(flow.page) \(store.folders.values.map(\.status)) \(flow.error ?? "")") }
        }
        switch command {
        case "sign-in": flow.signIn()
        case "sign-out": flow.signOut()
        case "home": flow.go(.home)
        case "open": if let id = store.folders.keys.first { flow.open(id) }
        case "source": if let id = store.account?.organizations.first?.id { flow.addWorkspace(to: id) }
        case "organization": flow.organizationName = value
        case "create-organization": flow.createOrganization()
        case "name": flow.workspaceName = value
        case "folder": flow.use(folder: URL(fileURLWithPath: value))
        case "new-folder": flow.startEmpty(in: URL(fileURLWithPath: value))
        case "create-workspace": flow.createWorkspace()
        case "download":
            let parts = value.split(separator: "|").map(String.init)
            if let workspace = store.account?.organizations.flatMap(\.folders).first(where: { $0.name == parts[0] }) {
                flow.download(workspace, into: URL(fileURLWithPath: parts[1]))
            }
        case "confirm-deletions": store.folders.values.forEach { $0.confirmDeletions() }
        case "undo-deletions": store.folders.values.forEach { $0.undoDeletions() }
        case "switcher":
            if let controller = (NSApp.delegate as? AppDelegate)?.keyController { controller.showWorkspaceSwitcher(from: controller.sidebar.switcher) }
        case "until": await until { "\(flow.page)".hasPrefix(value) }
        case "until-status": await until { !store.folders.isEmpty && store.folders.values.allSatisfy { $0.status.text.hasPrefix(value) } }
        case "until-offline": await until { store.isOffline }
        case "until-online": await until { !store.isOffline }
        case "wait": try? await Task.sleep(for: .seconds(Double(value) ?? 1))
        case "shot":
            try? await Task.sleep(for: .milliseconds(450))
            if let window = flow.window, let image = AppDelegate.windowImage(window) {
                try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: value))
            }
        case "log":
            let text = "\(flow.page) error=\(flow.error ?? "none") offline=\(store.isOffline) \(store.folders.values.map { "\($0.root.lastPathComponent): \($0.status.text)" })\n"
            try? Data(text.utf8).write(to: URL(fileURLWithPath: value))
        default: print("cloud script: unknown \(command)")
        }
    }
}
