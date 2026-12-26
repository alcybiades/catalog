import Foundation

/// Keeps one folder and one workspace on the server the same (docs/sync.md).
///
/// Each pass pulls the server's changes, scans the folder, decides what the
/// tree should be (`SyncMerge`), takes the disk there, then the server.
/// Every step can be interrupted anywhere: the next pass finds what was done
/// and carries on.
actor SyncEngine {
    struct Outcome: Equatable {
        /// Changes were sent, or something moved meanwhile: run again.
        var again = false
        /// Files left for later because they were being written, or
        /// couldn't be, by path within the folder.
        var waiting: [String] = []
    }
    struct Progress: Sendable, Equatable {
        enum Phase: Sendable { case checking, downloading, uploading }
        var phase: Phase
        var done = 0
        var total = 0
    }

    private let disk: SyncDisk
    private let store: SyncStateStore
    private let server: SyncServer
    private let onProgress: @Sendable (Progress) -> Void
    private var hashes: [UInt64: (FileStamp, SyncContent)] = [:]
    /// Deletions a person has agreed to (see `SyncError.manyDeletions`).
    private var approvedDeletions = 0
    private var running = false

    static let transfers = 4
    static let batch = 100

    init(disk: SyncDisk, store: SyncStateStore, server: SyncServer,
         onProgress: @escaping @Sendable (Progress) -> Void = { _ in }) {
        self.disk = disk
        self.store = store
        self.server = server
        self.onProgress = onProgress
    }

    var cursor: Int64 { store.cursor }

    /// A person confirmed that the files gone from the folder were meant to go.
    func approveDeletions(_ count: Int) { approvedDeletions = count }

    /// A person wants the files gone from the folder back: they're
    /// forgotten here, so the next pass downloads them like new ones.
    func restoreDeletions() throws {
        let found = try scan()
        for id in store.synced.keys where found.nodes[id] == nil { store.setSynced(id, nil) }
        try store.save()
    }

    /// Passes until both sides are the same.
    func sync() async throws -> Outcome {
        var outcome = Outcome()
        for _ in 0..<20 {
            outcome = try await pass()
            if !outcome.again { break }
        }
        return outcome
    }

    func pass() async throws -> Outcome {
        // Actor methods interleave at each await; a pass must not.
        guard !running else { return Outcome(again: true) }
        running = true
        defer { running = false; try? store.save() }
        onProgress(Progress(phase: .checking))
        try disk.checkRoot()
        disk.clearIncoming()
        if let pending = store.pending {
            // Whether it arrived last time or not, it's applied once.
            try await send(pending)
        }
        try await pull()
        var found = try scan()
        try checkDeletions(found)
        var outcome = Outcome(waiting: found.busy.map(relative))
        let desired = SyncMerge(synced: store.synced, local: found.nodes, remote: store.remote).desired()
        let held = try await updateDisk(&found, to: desired, &outcome)
        try await updateServer(found, to: desired, held: held, &outcome)
        try store.save()
        return outcome
    }

    private func relative(_ url: URL) -> String {
        let parts = url.standardizedFileURL.pathComponents, base = disk.root.standardizedFileURL.pathComponents
        return parts.dropFirst(base.count).joined(separator: "/")
    }

    // MARK: Reading both sides

    private func pull() async throws {
        while true {
            let page = try await server.changes(after: store.cursor)
            for node in page.nodes { store.setRemote(node) }
            store.setCursor(max(store.cursor, page.cursor))
            try store.save()
            if !page.hasMore { return }
        }
    }

    private func scan() throws -> SyncScan.Result {
        if hashes.isEmpty {
            for node in store.synced.values { if let content = node.content { hashes[node.stamp.inode] = (node.stamp, content) } }
        }
        var scan = SyncScan(disk: disk, synced: store.synced, remote: SyncMerge.live(store.remote), hashes: hashes)
        defer { hashes = scan.hashes }
        return try scan.run()
    }

    /// Emptying a folder by accident, or a disk that came back blank, must
    /// not quietly empty every other device.
    private func checkDeletions(_ found: SyncScan.Result) throws {
        let files = store.synced.filter { $0.value.kind == .file }
        let gone = files.keys.filter { found.nodes[$0] == nil && store.remote[$0]?.deleted == false }.count
        if gone > approvedDeletions, gone == files.count && gone > 3 || gone > max(50, files.count / 2) {
            throw SyncError.manyDeletions(gone)
        }
        if gone == 0 { approvedDeletions = 0 }
    }

    // MARK: Taking the disk there

    private func path(of id: UUID, in tree: [UUID: SyncPlace]) -> URL {
        var names: [String] = [], next: UUID? = id
        while let id = next, let place = tree[id] { names.append(place.name); next = place.parent }
        return names.reversed().reduce(disk.root) { $0.appendingPathComponent($1) }
    }

    /// Makes the folder match `desired`, and notes in the store what now
    /// agrees with the server. Returns items that couldn't be handled now
    /// (and so mustn't be reported to the server either).
    private func updateDisk(_ found: inout SyncScan.Result, to desired: [UUID: SyncMerge.Desired], _ outcome: inout Outcome) async throws -> Set<UUID> {
        var held = Set<UUID>()
        var tree = found.nodes.mapValues(\.place)
        let busy = found.busy.map { $0.standardizedFileURL.path }

        func hold(_ id: UUID, _ url: URL) {
            held.insert(id)
            outcome.waiting.append(relative(url))
        }
        for step in SyncTreePlan.steps(from: tree, to: desired.mapValues(\.place)) {
            switch step {
            case .create(let id, let place):
                if let parent = place.parent, held.contains(parent) { held.insert(id); continue }
                tree[id] = place
                guard desired[id]?.kind == .folder else { continue }
                let url = path(of: id, in: tree)
                do {
                    try disk.makeFolder(url)
                    guard let stamp = SyncDisk.stamp(url)?.stamp else { throw SyncError.contentChanged }
                    found.nodes[id] = LocalNode(place: place, kind: .folder, content: nil, stamp: stamp)
                } catch { hold(id, url) }
            case .move(let id, let place):
                let from = path(of: id, in: tree)
                var next = tree
                next[id] = place
                do {
                    if let parent = place.parent, held.contains(parent) { throw SyncError.contentChanged }
                    try disk.move(from, to: path(of: id, in: next))
                    tree = next
                    found.nodes[id]?.place = place
                } catch { hold(id, from) }
            case .remove(let id):
                let url = path(of: id, in: tree)
                do {
                    let place = url.standardizedFileURL.path
                    // Being written, or changed since the scan: look again first.
                    guard !busy.contains(where: { $0 == place || $0.hasPrefix(place + "/") }), let node = found.nodes[id],
                          let now = SyncDisk.stamp(url)?.stamp, node.kind == .folder || now.sameData(as: node.stamp) else {
                        throw SyncError.contentChanged
                    }
                    try disk.dispose(url)
                    var gone = [id], index = 0
                    let children = Dictionary(grouping: tree.keys) { tree[$0]?.parent }
                    while index < gone.count { gone += children[gone[index]] ?? []; index += 1 }
                    for id in gone { tree[id] = nil; found.nodes[id] = nil; store.setSynced(id, nil) }
                } catch { hold(id, url) }
            }
        }
        // Items gone from both sides.
        for id in store.synced.keys where found.nodes[id] == nil && desired[id] == nil && store.remote[id]?.deleted != false {
            store.setSynced(id, nil)
        }

        // Contents, a few at a time, each noted as it lands.
        struct Download { let id: UUID, url: URL, content: SyncContent, replacing: FileStamp? }
        var downloads: [Download] = []
        for (id, node) in desired where node.kind == .file && node.source == .remote && !held.contains(id) {
            guard let content = store.remote[id]?.content, found.nodes[id]?.content != content else { continue }
            downloads.append(Download(id: id, url: path(of: id, in: tree), content: content, replacing: found.nodes[id]?.stamp))
        }
        downloads.sort { $0.url.path < $1.url.path }
        var progress = Progress(phase: .downloading, total: downloads.count)
        if !downloads.isEmpty { onProgress(progress) }
        let server = self.server, disk = self.disk
        try await Self.concurrently(downloads, limit: Self.transfers) { item -> FileStamp? in
            let file = try disk.newIncomingFile()
            defer { try? FileManager.default.removeItem(at: file) }
            try await server.download(item.content, to: file)
            do { try disk.place(file, at: item.url, replacing: item.replacing) } catch { return nil }
            return SyncDisk.stamp(item.url)?.stamp
        } each: { item, stamp in
            progress.done += 1
            onProgress(progress)
            guard let stamp, let there = store.remote[item.id] else { hold(item.id, item.url); return }
            let place = desired[item.id]!.place
            found.nodes[item.id] = LocalNode(place: place, kind: .file, content: item.content, stamp: stamp)
            store.setSynced(item.id, SyncedNode(place: there.place, kind: .file, version: there.version, content: there.content, stamp: stamp))
            if progress.done % 20 == 0 { try store.save() }
        }

        // Everything else that's on both sides: the server's state is the
        // base for whatever this device still has to say about it.
        let live = SyncMerge.live(store.remote)
        for (id, node) in found.nodes where !held.contains(id) && desired[id] != nil {
            guard let there = live[id] else { continue }
            if node.content != there.content, var base = store.synced[id] {
                // Edited here: the version it was edited from stays the base
                // (and keeps its stamp, which vouches for its contents).
                base.place = there.place
                store.setSynced(id, base)
            } else {
                store.setSynced(id, SyncedNode(place: there.place, kind: node.kind, version: there.version, content: there.content, stamp: node.stamp))
            }
        }
        disk.clearIncoming()
        try store.save()
        if !held.isEmpty { outcome.waiting = Array(Set(outcome.waiting)).sorted() }
        return held
    }

    // MARK: Taking the server there

    private func updateServer(_ found: SyncScan.Result, to desired: [UUID: SyncMerge.Desired], held: Set<UUID>, _ outcome: inout Outcome) async throws {
        let live = SyncMerge.live(store.remote)
        let places = desired.mapValues(\.place)
        func isHeld(_ id: UUID) -> Bool {
            var next: UUID? = id
            while let id = next {
                if held.contains(id) { return true }
                // Its place in the new tree, the root included; mixing in the
                // server's place there could go round in circles.
                if let place = places[id] { next = place.parent } else { next = live[id]?.place.parent }
            }
            return false
        }
        // The item stays as the server has it when it couldn't be handled here.
        var target: [UUID: SyncPlace] = [:]
        for (id, place) in places { target[id] = isHeld(id) ? live[id]?.place : place }
        for id in held { if let place = live[id]?.place { target[id] = place } }

        var operations: [(operation: SyncOperation, file: UUID?)] = []
        func edited(_ id: UUID) -> SyncContent? {
            guard desired[id]?.kind == .file, !isHeld(id), let content = found.nodes[id]?.content else { return nil }
            return content
        }
        func save(_ id: UUID, _ there: RemoteNode) {
            guard let content = edited(id), let base = store.synced[id]?.version ?? there.version else { return }
            operations.append((.save(node: id, version: .timeOrdered(), base: base, content: content), id))
        }
        for step in SyncTreePlan.steps(from: live.mapValues(\.place), to: target) {
            switch step {
            case .create(let id, let place):
                if let there = store.remote[id] {
                    // Deleted there. Saving a file brings it back, and putting
                    // something in a folder brings that back.
                    guard desired[id]?.kind == .file else { continue }
                    save(id, there)
                    if there.place != place { operations.append((.move(node: id, place: place), nil)) }
                } else if desired[id]?.kind == .file {
                    guard let content = edited(id) else { continue }
                    operations.append((.createFile(node: id, place: place, version: .timeOrdered(), content: content), id))
                } else {
                    operations.append((.createFolder(node: id, place: place), nil))
                }
            case .move(let id, let place): operations.append((.move(node: id, place: place), nil))
            case .remove(let id): operations.append((.delete(node: id), nil))
            }
        }
        for id in desired.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            if let there = live[id], let content = edited(id), content != there.content { save(id, there) }
        }
        guard !operations.isEmpty else { return }

        let tree = found.nodes.mapValues(\.place)
        let server = self.server
        let stored = Set(live.values.compactMap(\.content))
        var progress = Progress(phase: .uploading, total: operations.filter { $0.file != nil }.count)
        onProgress(progress)
        for start in stride(from: 0, to: operations.count, by: Self.batch) {
            var batch = Array(operations[start..<min(start + Self.batch, operations.count)])
            let uploads: [(id: UUID, content: SyncContent, stamp: FileStamp, url: URL)] = batch.compactMap { entry in
                guard let id = entry.file, let node = found.nodes[id], let content = node.content else { return nil }
                return (id, content, node.stamp, path(of: id, in: tree))
            }
            var changed = Set<UUID>()
            try await Self.concurrently(uploads, limit: Self.transfers) { item -> Bool in
                guard SyncDisk.stamp(item.url)?.stamp.sameData(as: item.stamp) == true else { return false }
                if stored.contains(item.content) { return true }
                do { try await server.upload(item.content, from: item.url) } catch SyncError.contentChanged { return false }
                // The same file as was hashed, all through the upload.
                return SyncDisk.stamp(item.url)?.stamp.sameData(as: item.stamp) == true
            } each: { item, sent in
                progress.done += 1
                onProgress(progress)
                if !sent { changed.insert(item.id); outcome.waiting.append(relative(item.url)) }
            }
            batch.removeAll { $0.file.map(changed.contains) ?? false }
            guard !batch.isEmpty else { continue }
            let set = SyncChangeSet(id: .timeOrdered(), basedOn: store.cursor, clientTime: Self.now(), operations: batch.map(\.operation))
            let stamps = Dictionary(set.operations.compactMap { operation in found.nodes[operation.node].map { (operation.node, $0.stamp) } },
                                    uniquingKeysWith: { first, _ in first })
            let pending = SyncStateStore.Pending(set: set, stamps: stamps)
            store.setPending(pending)
            try store.save()
            try await send(pending)
            outcome.again = true
        }
    }

    private static func now() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = .current
        return formatter.string(from: Date())
    }

    /// Sends a stored change set and notes what came of it: the base for
    /// what this device does next. The next pull brings the server's own
    /// account, which differs where it merged, renamed or kept both.
    private func send(_ pending: SyncStateStore.Pending) async throws {
        let results: [SyncResult]
        do { results = try await server.commit(pending.set) } catch let error as SyncError {
            // Refused as a whole, so nothing of it was applied: worked out afresh.
            if case .refused = error { store.setPending(nil); try store.save() }
            throw error
        }
        store.setPending(nil)
        // Items that turned out to exist already go by their existing id.
        var joined: [UUID: UUID] = [:]
        func resolved(_ place: SyncPlace) -> SyncPlace {
            SyncPlace(parent: place.parent.map { joined[$0] ?? $0 }, name: place.name)
        }
        for (operation, result) in zip(pending.set.operations, results) where result.wasApplied {
            let id = operation.node, stamp = pending.stamps[id]
            switch operation {
            case .createFolder(_, let place):
                if result.status == "matched" { joined[id] = result.node }
                guard let stamp else { continue }
                store.setSynced(joined[id] ?? id, SyncedNode(place: resolved(place), kind: .folder, stamp: stamp))
            case .createFile(_, let place, let version, let content):
                if result.status == "matched" { joined[id] = result.node }
                guard let stamp else { continue }
                store.setSynced(joined[id] ?? id, SyncedNode(place: resolved(place), kind: .file, version: version, content: content, stamp: stamp))
            case .save(_, let version, _, let content):
                guard let stamp, var agreed = store.synced[id] else { continue }
                agreed.version = version
                agreed.content = content
                agreed.stamp = stamp
                store.setSynced(id, agreed)
            case .move(_, let place):
                guard var agreed = store.synced[id] else { continue }
                agreed.place = resolved(place)
                store.setSynced(id, agreed)
            case .delete: break // Forgotten once a pull shows it deleted.
            }
        }
        try store.save()
    }

    /// Runs `work` on each item, `limit` at a time, and `each` with every
    /// result back on this actor. The first failure stops the rest.
    private static func concurrently<Item: Sendable, Value: Sendable>(
        _ items: [Item], limit: Int, isolation: isolated SyncEngine? = #isolation,
        _ work: @escaping @Sendable (Item) async throws -> Value, each: (Item, Value) throws -> Void) async throws {
        try await withThrowingTaskGroup(of: (Int, Value).self) { group in
            var next = 0
            func add() {
                guard next < items.count else { return }
                let index = next, item = items[index]
                next += 1
                group.addTask { (index, try await work(item)) }
            }
            for _ in 0..<limit { add() }
            while let (index, value) = try await group.next() {
                try each(items[index], value)
                add()
            }
        }
    }
}
