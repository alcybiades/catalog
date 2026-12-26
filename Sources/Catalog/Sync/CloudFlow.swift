import AppKit
import SwiftUI

/// What the Catalog Cloud window shows and does: setting up (sign in, an
/// organization, a first workspace), then what's there and how it's syncing.
@MainActor
final class CloudFlow: ObservableObject {
    enum Page: Equatable {
        case welcome, signingIn, organization, source, details
        /// A workspace's first sync, by its local id.
        case firstSync(UUID)
        case home
    }

    let store = CloudStore.shared
    weak var window: NSWindow?
    @Published private(set) var page: Page = .welcome
    @Published private(set) var isBusy = false
    @Published var error: String?

    // What's being filled in. The ids are made once, so trying again after
    // a lost reply doesn't make a second one.
    @Published var organizationName = ""
    @Published var workspaceName = ""
    @Published var symbol = "film"
    @Published var color = "purple"
    /// The folder to sync, or for a new one the folder to make it in.
    @Published private(set) var folder: URL?
    @Published private(set) var isNewFolder = false
    @Published private(set) var contents: FolderContents?
    private var organizationID = UUID.timeOrdered()
    private var workspaceID = UUID.timeOrdered()
    private(set) var organization: UUID?
    private var signingIn: Task<Void, Never>?
    private var counting: Task<Void, Never>?

    /// Where someone returning to the window should be.
    func resume() {
        error = nil
        guard !isBusy, page != .signingIn else { return }
        guard store.session != nil, let account = store.account else { page = .welcome; return }
        if account.organizations.isEmpty {
            page = .organization
        } else if account.organizations.allSatisfy(\.folders.isEmpty) {
            if page != .details { addWorkspace(to: account.organizations[0].id) }
        } else if page == .welcome { page = .home }
    }

    /// Whether this is someone's first time through (the steps are numbered).
    var isFirstRun: Bool { store.account?.organizations.allSatisfy(\.folders.isEmpty) ?? true }
    var canGoHome: Bool { !(store.account?.organizations.isEmpty ?? true) }
    func go(_ page: Page) { error = nil; self.page = page }

    // MARK: Signing in

    func signIn() {
        error = nil
        page = .signingIn
        signingIn = Task {
            do {
                try await store.signIn(from: window)
                page = .welcome
                resume()
                window?.makeKeyAndOrderFront(nil)
            } catch {
                page = .welcome
                if !(error is CancellationError), !isCancelled(error) { self.error = CloudStore.message(for: error) }
            }
        }
    }
    private func isCancelled(_ error: Error) -> Bool { if case CloudSignIn.Failure.cancelled = error { true } else { false } }
    func cancelSignIn() { signingIn?.cancel(); page = .welcome }

    func signOut() {
        store.signOut()
        organizationName = ""
        go(.welcome)
    }

    private func run(_ work: @escaping () async throws -> Void) {
        guard !isBusy else { return }
        isBusy = true
        error = nil
        Task {
            do { try await work() } catch {
                self.error = CloudStore.message(for: error)
                if error as? SyncError == .signedOut { page = .welcome }
            }
            isBusy = false
        }
    }

    // MARK: Organizations

    static func isUsable(_ name: String) -> Bool {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return !name.isEmpty && !name.contains("/") && name.utf8.count <= 255
    }

    func addOrganization() { organizationName = ""; organizationID = .timeOrdered(); go(.organization) }

    func createOrganization() {
        guard Self.isUsable(organizationName) else { return }
        let id = organizationID, name = organizationName.trimmingCharacters(in: .whitespacesAndNewlines)
        run { [self] in
            try await store.createOrganization(id, name: name)
            organizationID = .timeOrdered()
            addWorkspace(to: id)
        }
    }

    func rename(_ organization: CloudAccount.Organization) {
        ask("Rename Organization", organization.name) { [self] name in
            run { try await self.store.renameOrganization(organization.id, to: name) }
        }
    }
    func rename(_ workspace: CloudAccount.Workspace) {
        ask("Rename Workspace", workspace.name) { [self] name in
            run { try await self.store.renameWorkspace(workspace, to: name) }
        }
    }
    private func ask(_ title: String, _ name: String, _ done: @escaping (String) -> Void) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "The new name shows on all your devices."
        let field = NSTextField(string: name)
        field.frame = NSRect(x: 0, y: 0, width: 230, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        alert.beginSheetModal(for: window) { response in
            let new = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if response == .alertFirstButtonReturn, new != name, Self.isUsable(new) { done(new) }
        }
    }

    // MARK: Workspaces

    func addWorkspace(to organization: UUID) {
        self.organization = organization
        workspaceID = .timeOrdered()
        workspaceName = ""
        folder = nil
        contents = nil
        go(.source)
    }

    /// Workspaces on this Mac that don't sync yet.
    var localWorkspaces: [WorkspaceGroup] {
        WorkspaceGroupStore.shared.workspaces.filter { $0.cloud == nil && WorkspaceGroupStore.shared.resolve($0) != nil }
    }

    func use(_ workspace: WorkspaceGroup) {
        symbol = workspace.symbol
        color = workspace.color
        use(folder: WorkspaceGroupStore.shared.resolve(workspace) ?? workspace.rootURL, name: workspace.name)
    }

    func use(folder url: URL, name: String? = nil) {
        let url = url.standardizedFileURL
        if let problem = Self.problem(with: url) { error = problem; return }
        if name == nil, let error = WorkspaceGroupStore.shared.validateRoot(url) {
            // A workspace on this Mac already: sync that one.
            if case .alreadyWorkspace = error, let own = localWorkspaces.first(where: { $0.root == url.path }) { use(own); return }
            self.error = error.message
            return
        }
        folder = url
        isNewFolder = false
        workspaceName = name ?? url.lastPathComponent
        count(url)
        go(.details)
    }

    func startEmpty() { startEmpty(in: FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first) }
    func startEmpty(in parent: URL?) {
        folder = parent
        isNewFolder = true
        contents = nil
        go(.details)
    }

    func chooseFolder() {
        choose("Choose the folder to sync. Everything in it will belong to the workspace.", "Choose") { [self] in use(folder: $0) }
    }
    func choosePlace() {
        choose("Choose where to make the workspace’s folder.", "Choose") { [self] in folder = $0 }
    }
    private func choose(_ message: String, _ prompt: String, _ done: @escaping (URL) -> Void) {
        guard let window else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.message = message
        panel.prompt = prompt
        panel.beginSheetModal(for: window) { response in
            if response == .OK, let url = panel.url { done(url) }
        }
    }

    /// Folders that hold far more than a workspace.
    static func problem(with url: URL) -> String? {
        let path = url.resolvingSymlinksInPath().path, home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        // `/`, `/Users`, `/Applications` and the like, and anyone's home.
        let parts = path.split(separator: "/")
        if parts.count < 2 || parts.count == 2 && parts[0] == "Users" { return "That folder holds far more than a project. Choose one with just the project in it." }
        if WorkspaceGroup.isWithin(home, path) { return "That folder holds your whole home folder. Choose one with just the project in it." }
        if WorkspaceGroup.isWithin(path, home + "/Library") && !path.contains("/Mobile Documents/") { return "Apps keep their own files there. Choose a folder of yours." }
        return nil
    }

    /// Where the workspace's folder is, or will be.
    var destination: URL? {
        guard let folder else { return nil }
        let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines)
        return isNewFolder ? folder.appendingPathComponent(name.isEmpty ? "Untitled" : name, isDirectory: true) : folder
    }
    /// Another service syncing the same folder would fight with this one.
    var isInICloud: Bool { folder.map(FileManager.default.isUbiquitousItem) ?? false }

    func createWorkspace() {
        guard let organization, let root = destination, Self.isUsable(workspaceName) else { return }
        let name = workspaceName.trimmingCharacters(in: .whitespacesAndNewlines), id = workspaceID, isNew = isNewFolder
        run { [self] in
            if isNew {
                if FileManager.default.fileExists(atPath: root.path) {
                    // Made by an earlier try that failed later on, and still empty.
                    guard (try? FileManager.default.contentsOfDirectory(atPath: root.path))?.isEmpty == true else {
                        error = "There’s already a folder named “\(root.lastPathComponent)” there. Choose another name or place, or go back and use that folder."
                        return
                    }
                } else { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
            }
            let group = try await store.createWorkspace(id, in: organization, name: name, symbol: symbol, color: color, root: root)
            page = .firstSync(group.id)
        }
    }

    /// Brings a workspace made on another device to this Mac.
    func download(_ workspace: CloudAccount.Workspace) {
        choose("Choose where to keep “\(workspace.name)”. A folder of that name is made there.", "Download") { [self] in
            download(workspace, into: $0)
        }
    }
    func download(_ workspace: CloudAccount.Workspace, into parent: URL) {
        do {
            var root = parent.appendingPathComponent(workspace.name, isDirectory: true), number = 2
            while FileManager.default.fileExists(atPath: root.path) {
                root = parent.appendingPathComponent("\(workspace.name) \(number)", isDirectory: true)
                number += 1
            }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            go(.firstSync(try store.openWorkspace(workspace, root: root).id))
        } catch { self.error = CloudStore.message(for: error) }
    }

    func turnOff(_ group: WorkspaceGroup) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = "Stop syncing “\(group.name)” on this Mac?"
        alert.informativeText = "The folder and everything in it stay here, and the workspace stays in Catalog Cloud. Changes just stop going back and forth."
        alert.addButton(withTitle: "Stop Syncing")
        alert.addButton(withTitle: "Cancel")
        alert.beginSheetModal(for: window) { [store] in if $0 == .alertFirstButtonReturn { store.turnOff(group.id) } }
    }

    func open(_ group: UUID) {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        let controller = app.keyController ?? app.makeWindow()
        controller.switchWorkspace(to: group)
        // An empty window with its sidebar hidden wouldn't show it opened.
        if controller.sidebarCollapsed { controller.sidebar.onToggleSidebar?() }
        if !AppState.isTesting { controller.window?.makeKeyAndOrderFront(nil) }
        window?.close()
    }

    /// How much is in a folder, counting what would sync.
    struct FolderContents: Equatable { var files = 0; var bytes: Int64 = 0 }
    private func count(_ url: URL) {
        contents = nil
        counting?.cancel()
        let work = Task.detached { () -> FolderContents? in
            let disk = SyncDisk(root: url) { _ in }
            var total = FolderContents(), queue = [url]
            while let folder = queue.popLast() {
                if Task.isCancelled { return nil }
                for entry in (try? disk.list(folder)) ?? [] {
                    if entry.isFolder { queue.append(folder.appendingPathComponent(entry.name)) } else { total.files += 1; total.bytes += entry.stamp.size }
                }
            }
            return total
        }
        counting = Task {
            let total = await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
            if !Task.isCancelled { contents = total }
        }
    }
}

/// The window (Catalog ▸ Catalog Cloud…).
@MainActor
enum CloudWindow {
    private static var window: NSWindow?
    static let flow = CloudFlow()

    static func show() {
        if window == nil {
            let new = CatalogWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 540),
                                    styleMask: [.titled, .fullSizeContentView, .closable, .miniaturizable], backing: .buffered, defer: false)
            new.title = "Catalog Cloud"
            new.isReleasedWhenClosed = false
            new.isMovableByWindowBackground = true
            let container = applyTerminalBackdrop(to: new, windowButtons: true)
            let host = NSHostingView(rootView: ThemedColorScheme(content: CloudView(flow: flow, store: .shared)))
            host.sizingOptions = []
            host.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(host)
            NSLayoutConstraint.activate([
                host.leadingAnchor.constraint(equalTo: container.leadingAnchor), host.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                host.topAnchor.constraint(equalTo: container.topAnchor), host.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
            ThemeAppearance.follow(new) { applyThemeBackdrop(to: $0) }
            new.center()
            flow.window = new
            window = new
        }
        flow.resume()
        if AppState.isTesting { window?.orderBack(nil) } else { window?.makeKeyAndOrderFront(nil) }
        if CloudStore.shared.session != nil { Task { try? await CloudStore.shared.refresh(); flow.resume() } }
    }
}
