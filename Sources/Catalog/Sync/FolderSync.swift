import AppKit
import CoreServices

/// Keeps one workspace's folder in sync while Catalog runs: watches it,
/// runs the engine when either side changes, and says how that's going.
@MainActor
final class FolderSync: ObservableObject {
    enum Status: Equatable {
        case checking
        case downloading(Int, Int)
        case uploading(Int, Int)
        case upToDate
        /// In step but for these files, which are in use or can't be written.
        case waiting([String])
        case offline
        /// This many files are gone from the folder; a person should say whether that was meant.
        case confirmDeletions(Int)
        case folderMissing
        case signedOut
        case noAccess
        case trouble(String)

        var isWorking: Bool {
            switch self {
            case .checking, .downloading, .uploading: true
            default: false
            }
        }
        /// Something only a person can settle.
        var needsAttention: Bool {
            switch self {
            case .confirmDeletions, .folderMissing, .signedOut, .noAccess, .trouble: true
            default: false
            }
        }
        var text: String {
            switch self {
            case .checking: "Checking for changes…"
            case .downloading(let done, let total): "Downloading \(done.formatted()) of \(total.formatted())…"
            case .uploading(let done, let total): total == 0 ? "Sending changes…" : "Uploading \(done.formatted()) of \(total.formatted())…"
            case .upToDate: "Up to date"
            case .waiting(let files): files.count == 1 ? "Waiting for “\((files[0] as NSString).lastPathComponent)”" : "Waiting for \(files.count) files in use"
            case .offline: "Offline. Changes will sync later."
            case .confirmDeletions(let count): "\(count.formatted()) files were removed from this folder"
            case .folderMissing: "The folder can’t be found"
            case .signedOut: "Paused. Sign in to continue."
            case .noAccess: "This account can’t open the workspace"
            case .trouble(let detail): "Having trouble syncing (\(detail)). Trying again."
            }
        }
    }

    let group: UUID
    let binding: CloudBinding
    let root: URL
    @Published private(set) var status: Status = .checking

    private let client: CloudClient
    private var engine: SyncEngine?
    private var task: Task<Void, Never>?
    private var again = false
    private var timer: Timer?
    private var firstChange: Date?
    private var failures = 0
    private var stream: FSEventStreamRef?
    /// The server's last change number taken in.
    private(set) var cursor: Int64 = 0

    /// How long the folder must be quiet before its changes are sent, and
    /// the longest they wait. Every save sent is kept for good, so a burst of
    /// autosaves while typing goes up as one.
    static let quiet: TimeInterval = 3, longest: TimeInterval = 20

    init(group: UUID, binding: CloudBinding, root: URL, client: CloudClient) {
        self.group = group
        self.binding = binding
        self.root = root
        self.client = client
        watch()
        sync()
    }

    /// Runs of stopped syncs that may still be finishing a step, by state.
    /// The next sync of the same state waits, so two never share it.
    private static var ending: [UUID: Task<Void, Never>] = [:]

    func stop() {
        timer?.invalidate()
        if let task { task.cancel(); Self.ending[binding.state] = task }
        if let stream { FSEventStreamStop(stream); FSEventStreamInvalidate(stream); FSEventStreamRelease(stream) }
        stream = nil
        engine = nil
    }

    static func stateDirectory(_ binding: CloudBinding) -> URL {
        AppState.supportDirectory.appendingPathComponent("Sync/\(binding.state.uuidString)", isDirectory: true)
    }

    // MARK: When

    /// Runs now, or once more after the run under way.
    func sync() {
        timer?.invalidate()
        firstChange = nil
        guard task == nil else { again = true; return }
        again = false
        task = Task { [weak self] in
            await self?.run()
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            if self.again { self.sync() }
        }
    }

    /// The server is at `latest`.
    func serverChanged(_ latest: Int64) {
        if latest > cursor || status == .offline { sync() }
    }

    private func schedule(after delay: TimeInterval) {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.sync() }
        }
    }

    private func folderChanged() {
        let first = firstChange ?? Date()
        firstChange = first
        schedule(after: max(0, min(Self.quiet, Self.longest - Date().timeIntervalSince(first))))
    }

    private func watch() {
        final class Weak { weak var owner: FolderSync?; let root: String; init(_ owner: FolderSync, _ root: String) { self.owner = owner; self.root = root } }
        let path = Workspace.canonicalPath(root)
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passRetained(Weak(self, path)).toOpaque(), retain: nil,
                                           release: { Unmanaged<Weak>.fromOpaque($0!).release() }, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, _, paths, _, _ in
            guard let info, let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
            let box = Unmanaged<Weak>.fromOpaque(info).takeUnretainedValue()
            // Hidden items (sync's own downloads among them) never sync.
            guard paths.contains(where: { !$0.dropFirst(box.root.count).contains("/.") }) else { return }
            MainActor.assumeIsolated { box.owner?.folderChanged() }
        }
        guard let stream = FSEventStreamCreate(nil, callback, &context, [path] as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 0.5,
                                               FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes)) else { return }
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
        self.stream = stream
    }

    // MARK: Running

    private func run() async {
        do {
            let engine = try await loadedEngine()
            let outcome = try await engine.sync()
            guard !Task.isCancelled else { return }
            cursor = await engine.cursor
            failures = 0
            status = outcome.waiting.isEmpty ? .upToDate : .waiting(outcome.waiting)
            if outcome.again || !outcome.waiting.isEmpty { schedule(after: 5) }
        } catch is CancellationError {
        } catch {
            guard !Task.isCancelled else { return }
            failures += 1
            let wait = min(120, pow(2, Double(min(failures, 7))))
            switch error as? SyncError {
            case .offline: status = .offline; schedule(after: wait)
            case .signedOut: status = .signedOut; CloudStore.shared.sessionEnded()
            case .noAccess: status = .noAccess; schedule(after: 300)
            case .folderMissing: status = .folderMissing; schedule(after: 30)
            case .manyDeletions(let count): status = .confirmDeletions(count)
            case .unreadable(let name): status = .trouble("“\(name)” can’t be read"); schedule(after: 60)
            case .contentChanged: schedule(after: 5)
            case .damagedDownload: status = .trouble("a download was damaged"); schedule(after: wait)
            case .refused(let code), .server(let code): status = .trouble(code); schedule(after: wait)
            case nil: status = .trouble((error as NSError).localizedDescription); schedule(after: wait)
            }
        }
    }

    private func loadedEngine() async throws -> SyncEngine {
        if let engine { return engine }
        if let last = Self.ending.removeValue(forKey: binding.state) { await last.value }
        try Task.checkCancellation()
        let root = self.root, directory = Self.stateDirectory(binding), server = CloudWorkspace(client: client, id: binding.workspace)
        let report: @Sendable (SyncEngine.Progress) -> Void = { progress in
            Task { @MainActor [weak self] in self?.show(progress) }
        }
        // Reading a large workspace's state takes a moment.
        let engine = try await Task.detached {
            try Self.checkFolder(root, directory)
            return SyncEngine(disk: SyncDisk(root: root, dispose: Self.dispose), store: try SyncStateStore(directory: directory), server: server, onProgress: report)
        }.value
        self.engine = engine
        return engine
    }

    private func show(_ progress: SyncEngine.Progress) {
        // Only what takes a while is worth saying, and only while running.
        guard task != nil else { return }
        switch progress.phase {
        case .checking: if !status.isWorking, status != .upToDate { status = .checking }
        case .downloading: status = .downloading(progress.done, progress.total)
        case .uploading: status = .uploading(progress.done, progress.total)
        }
    }

    /// The saved state speaks of one folder. If another is at its place now
    /// (restored from a backup, or located by hand), what's missing from it
    /// wasn't deleted by anyone: start afresh, matching by place and contents.
    private nonisolated static func checkFolder(_ root: URL, _ directory: URL) throws {
        guard let inode = SyncDisk.stamp(root.resolvingSymlinksInPath())?.stamp.inode else { throw SyncError.folderMissing }
        let note = directory.appendingPathComponent("folder")
        if let known = try? String(contentsOf: note, encoding: .utf8), known != "\(inode)" { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("\(inode)".utf8).write(to: note)
    }

    /// Files deleted on another device go to the Trash. Test runs, which must
    /// never reach it, and disks without one use a folder of Catalog's own.
    private nonisolated static let dispose: @Sendable (URL) throws -> Void = { url in
        if !AppState.isTesting, (try? FileManager.default.trashItem(at: url, resultingItemURL: nil)) != nil { return }
        let folder = AppState.supportDirectory.appendingPathComponent("Removed by Sync/\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.moveItem(at: url, to: folder.appendingPathComponent(url.lastPathComponent))
    }

    // MARK: Deciding about many deletions

    func confirmDeletions() {
        guard case .confirmDeletions(let count) = status, let engine else { return }
        status = .checking
        Task { await engine.approveDeletions(count); sync() }
    }

    func undoDeletions() {
        guard case .confirmDeletions = status, let engine else { return }
        status = .checking
        Task { try? await engine.restoreDeletions(); sync() }
    }
}
