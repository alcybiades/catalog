import AppKit
import Network

/// Catalog Cloud in this app: who's signed in, what they can open, and the
/// workspaces syncing on this Mac. Off until someone signs in; nothing in
/// Catalog needs it (docs/sync.md).
@MainActor
final class CloudStore: ObservableObject {
    static let shared = CloudStore()

    @Published private(set) var session: CloudSession?
    /// As last fetched; kept across launches so it shows offline too.
    @Published private(set) var account: CloudAccount?
    @Published private(set) var isOffline = false
    /// By local workspace id.
    @Published private(set) var folders: [UUID: FolderSync] = [:]

    let configuration = CloudConfiguration.current
    private var live: Task<Void, Never>?
    private let network = NWPathMonitor()
    private static let accountKey = "cloudAccount", deviceKey = "cloudDevice"
    private let urlSession = CloudClient.makeSession()

    private var defaults: UserDefaults { AppState.defaults }
    private var groups: WorkspaceGroupStore { .shared }
    private var client: CloudClient? {
        guard let configuration, let session else { return nil }
        return CloudClient(base: configuration.url, token: session.token, session: urlSession)
    }

    private init() {
        // The Keychain is read only when someone signed in here before.
        guard configuration != nil, let data = defaults.data(forKey: Self.accountKey) else { return }
        account = try? JSONDecoder().decode(CloudAccount.self, from: data)
        session = CloudKeychain.read()
    }

    /// At launch, once windows are up.
    func start() {
        guard configuration != nil else { return }
        let center = NotificationCenter.default
        center.addObserver(forName: WorkspaceGroupStore.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateFolders() }
        }
        for name in [NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.connect() } }
        }
        network.pathUpdateHandler = { [weak self] path in
            guard path.status == .satisfied else { return }
            Task { @MainActor in if self?.isOffline == true { self?.connect() } }
        }
        network.start(queue: .main)
        updateFolders()
        connect()
    }

    // MARK: Account

    private var device: CloudDevice {
        let id = defaults.string(forKey: Self.deviceKey).flatMap(UUID.init) ?? UUID.timeOrdered()
        defaults.set(id.uuidString, forKey: Self.deviceKey)
        return CloudDevice(id: id, name: Host.current().localizedName ?? "Mac", platform: "macos")
    }

    private func requireClient() throws -> CloudClient {
        guard let client else { throw SyncError.signedOut }
        return client
    }

    private func setAccount(_ account: CloudAccount) {
        isOffline = false
        guard account != self.account else { return }
        self.account = account
        defaults.set(try? JSONEncoder().encode(account), forKey: Self.accountKey)
    }

    func signIn(from window: NSWindow?) async throws {
        guard let configuration else { throw SyncError.refused("not_configured") }
        let token = try await CloudSignIn(window: window).idToken(configuration)
        try Task.checkCancellation()
        let session = try await CloudClient(base: configuration.url, token: nil, session: urlSession).signIn(idToken: token, device: device)
        let account = try await CloudClient(base: configuration.url, token: session.token, session: urlSession).account()
        try Task.checkCancellation()
        CloudKeychain.write(session)
        self.session = session
        setAccount(account)
        restartFolders()
        connect()
    }

    func signOut() {
        if let client { Task { try? await client.signOut() } }
        sessionEnded()
        account = nil
        defaults.removeObject(forKey: Self.accountKey)
    }

    /// The server no longer knows this session. Syncing pauses; files,
    /// workspaces and what's left to send all stay.
    func sessionEnded() {
        guard session != nil else { return }
        session = nil
        CloudKeychain.write(nil)
        live?.cancel()
        restartFolders()
    }

    func refresh() async throws { setAccount(try await requireClient().account()) }

    func createOrganization(_ id: UUID, name: String) async throws { setAccount(try await requireClient().createOrganization(id, name: name)) }
    func renameOrganization(_ id: UUID, to name: String) async throws { setAccount(try await requireClient().renameOrganization(id, to: name)) }
    func renameWorkspace(_ workspace: CloudAccount.Workspace, to name: String) async throws {
        setAccount(try await requireClient().renameWorkspace(workspace.id, in: workspace.organizationId, to: name))
        if let group = localGroup(workspace.id) { groups.renameWorkspace(group.id, to: name) }
    }

    // MARK: Workspaces

    /// The workspace on this Mac that syncs with a cloud one.
    func localGroup(_ workspace: UUID) -> WorkspaceGroup? { groups.workspaces.first { $0.cloud?.workspace == workspace } }

    /// Makes a workspace in the cloud from the folder at `root`, a
    /// workspace on this Mac already or made one now, and starts syncing it.
    func createWorkspace(_ id: UUID, in organization: UUID, name: String, symbol: String, color: String, root: URL) async throws -> WorkspaceGroup {
        let existing = groups.workspaces.first { $0.root == root.standardizedFileURL.path }
        if existing == nil, let error = groups.validateRoot(root) { throw error }
        setAccount(try await requireClient().createWorkspace(id, in: organization, name: name))
        if let existing {
            groups.renameWorkspace(existing.id, to: name)
            groups.setAppearance(existing.id, symbol: symbol, color: color)
        }
        return try bind(root: root, existing: existing, to: id, organization, name: name, symbol: symbol, color: color)
    }

    /// Brings a cloud workspace to this Mac, into `root`. Files already
    /// there are matched to the workspace's, or added to it.
    func openWorkspace(_ workspace: CloudAccount.Workspace, root: URL) throws -> WorkspaceGroup {
        let existing = groups.workspaces.first { $0.root == root.standardizedFileURL.path && $0.cloud == nil }
        return try bind(root: root, existing: existing, to: workspace.id, workspace.organizationId, name: workspace.name, symbol: "star", color: "purple")
    }

    private func bind(root: URL, existing: WorkspaceGroup?, to workspace: UUID, _ organization: UUID,
                      name: String, symbol: String, color: String) throws -> WorkspaceGroup {
        let group = try existing ?? groups.addWorkspace(root: root, name: name, symbol: symbol, color: color).get()
        groups.setCloud(group.id, CloudBinding(workspace: workspace, organization: organization))
        updateFolders()
        connect()
        return groups.workspace(group.id) ?? group
    }

    /// Stops syncing a workspace on this Mac. Its folder stays an ordinary
    /// workspace here, and the cloud's copy stays there.
    func turnOff(_ group: UUID) { groups.setCloud(group, nil); updateFolders() }

    // MARK: Syncing

    private func restartFolders() {
        folders.values.forEach { $0.stop() }
        folders = [:]
        updateFolders()
    }

    /// One `FolderSync` for each workspace that syncs, at its folder's place now.
    private func updateFolders() {
        guard let client else { if !folders.isEmpty { folders.values.forEach { $0.stop() }; folders = [:] }; return }
        var next = folders
        for (id, folder) in folders {
            let group = groups.workspace(id)
            guard group?.cloud != folder.binding || group?.root != folder.root.path else { continue }
            folder.stop()
            next[id] = nil
            // Only the bookkeeping of a workspace that no longer syncs.
            if group?.cloud != folder.binding { try? FileManager.default.removeItem(at: FolderSync.stateDirectory(folder.binding)) }
        }
        for group in groups.workspaces where next[group.id] == nil {
            guard let binding = group.cloud else { continue }
            next[group.id] = FolderSync(group: group.id, binding: binding, root: groups.resolve(group) ?? group.rootURL, client: client)
        }
        if next.keys != folders.keys || next.contains(where: { folders[$0.key] !== $0.value }) { folders = next }
    }

    /// Listens for changes on the server: over an open stream while Catalog
    /// is in use, by asking now and then in the background (an open stream
    /// keeps a server running).
    private func connect() {
        live?.cancel()
        guard let client else { return }
        let active = NSApp.isActive || AppState.isTesting
        live = Task { [weak self] in
            var failures = 0
            while !Task.isCancelled {
                do {
                    try await self?.refresh()
                    self?.compare()
                    failures = 0
                    if active { try await self?.listen(client) } else { try await Task.sleep(for: .seconds(60)) }
                } catch is CancellationError { return } catch {
                    if Task.isCancelled { return }
                    if error as? SyncError == .signedOut { self?.sessionEnded(); return }
                    self?.isOffline = true
                    failures += 1
                    try? await Task.sleep(for: .seconds(min(60, pow(2, Double(min(failures, 6))))))
                }
            }
        }
    }

    private func compare() {
        for folder in folders.values {
            if let latest = account?.workspace(folder.binding.workspace)?.latestChange { folder.serverChanged(latest) }
        }
    }

    /// The server-sent event stream, until it ends (normal, at least hourly).
    private func listen(_ client: CloudClient) async throws {
        struct Change: Decodable { let workspaceId: UUID; let latestChange: Int64 }
        var request = try client.request("GET", "v1/events", nil)
        // A comment comes every 25 seconds; a minute of nothing means it's gone.
        request.timeoutInterval = 60
        do {
            let (bytes, response) = try await urlSession.bytes(for: request)
            if (response as? HTTPURLResponse)?.statusCode == 401 { throw SyncError.signedOut }
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw SyncError.server("events") }
            for try await line in bytes.lines where line.hasPrefix("data: ") {
                guard let change = try? JSONDecoder().decode(Change.self, from: Data(line.dropFirst(6).utf8)) else { continue }
                for folder in folders.values where folder.binding.workspace == change.workspaceId { folder.serverChanged(change.latestChange) }
            }
        } catch { throw CloudClient.translate(error) }
        try await Task.sleep(for: .seconds(1))
    }

    /// What to tell a person when something they asked for failed.
    static func message(for error: Error) -> String {
        if let error = error as? WorkspaceRootError { return error.message }
        switch error as? SyncError {
        case .offline: return "Catalog can’t reach the server. Check your internet connection, then try again."
        case .signedOut: return "Your sign-in has ended. Sign in again to continue."
        case .noAccess: return "This account doesn’t have access to that."
        case .refused("not_invited"): return "This Google account hasn’t been invited to Catalog Cloud yet. Try another account."
        case .refused("name_taken"): return "This organization already has a workspace with that name."
        case .refused("invalid_name"): return "That name can’t be used. Try a shorter one, without a slash."
        case .refused("not_configured"): return "This copy of Catalog wasn’t built with a Catalog Cloud address."
        case .refused(let code), .server(let code): return "Something went wrong on the server (\(code)). Try again in a moment."
        default: break
        }
        if case CloudSignIn.Failure.declined(let reason) = error { return "Google didn’t finish signing you in (\(reason)). Try again." }
        return (error as NSError).localizedDescription
    }
}
