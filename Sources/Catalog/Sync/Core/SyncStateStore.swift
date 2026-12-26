import Foundation

/// One workspace's sync state on this device: a JSON snapshot plus a journal
/// of the changes since, so saving one file's progress in a large workspace
/// writes one line. A line cut short by a crash is ignored.
///
/// Losing the state is safe: the next sync matches files to the server's by
/// place and contents, and keeps both copies where they differ.
final class SyncStateStore {
    struct Snapshot: Codable {
        var version = 1
        var cursor: Int64 = 0
        var remote: [RemoteNode] = []
        var synced: [Synced] = []
        var pending: Pending?
    }
    /// A change set on its way, with the stamps of the files it describes.
    struct Pending: Codable, Equatable {
        var set: SyncChangeSet
        var stamps: [UUID: FileStamp]
    }
    struct Synced: Codable { var id: UUID; var node: SyncedNode? }
    private struct Entry: Codable {
        var cursor: Int64?
        var remote: RemoteNode?
        var synced: Synced?
        var pending: [Pending]?
    }

    private(set) var cursor: Int64 = 0
    private(set) var remote: [UUID: RemoteNode] = [:]
    private(set) var synced: [UUID: SyncedNode] = [:]
    /// Sent but not known to have arrived; sent again, unchanged, first.
    private(set) var pending: Pending?

    private let snapshotURL: URL
    private let journalURL: URL
    private var unsaved: [Entry] = []
    private var journalLines = 0
    private let encoder = JSONEncoder()

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        snapshotURL = directory.appendingPathComponent("state.json")
        journalURL = directory.appendingPathComponent("journal.jsonl")
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: snapshotURL) {
            if let snapshot = try? decoder.decode(Snapshot.self, from: data) {
                cursor = snapshot.cursor
                pending = snapshot.pending
                for node in snapshot.remote { remote[node.id] = node }
                for entry in snapshot.synced { synced[entry.id] = entry.node }
            } else {
                // Damaged: kept aside, and synced afresh.
                let aside = directory.appendingPathComponent("damaged-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: aside, withIntermediateDirectories: true)
                for url in [snapshotURL, journalURL] {
                    try? FileManager.default.moveItem(at: url, to: aside.appendingPathComponent(url.lastPathComponent))
                }
            }
        }
        if let journal = try? Data(contentsOf: journalURL) {
            for line in journal.split(separator: UInt8(ascii: "\n")) {
                guard let entry = try? decoder.decode(Entry.self, from: line) else { break }
                apply(entry)
                journalLines += 1
            }
        }
        // Also drops a line cut short, before anything is added after it.
        if FileManager.default.fileExists(atPath: journalURL.path) { try compact() }
    }

    private func apply(_ entry: Entry) {
        if let node = entry.remote { remote[node.id] = node }
        if let entry = entry.synced { synced[entry.id] = entry.node }
        if let list = entry.pending { pending = list.first }
        if let value = entry.cursor { cursor = value }
    }

    private func record(_ entry: Entry) { apply(entry); unsaved.append(entry) }
    func setRemote(_ node: RemoteNode) { if remote[node.id] != node { record(Entry(remote: node)) } }
    func setSynced(_ id: UUID, _ node: SyncedNode?) { if synced[id] != node { record(Entry(synced: Synced(id: id, node: node))) } }
    func setPending(_ set: Pending?) { if pending != set { record(Entry(pending: set.map { [$0] } ?? [])) } }
    func setCursor(_ value: Int64) { if cursor != value { record(Entry(cursor: value)) } }

    /// Writes what changed since the last save, durably.
    func save() throws {
        guard !unsaved.isEmpty else { return }
        var data = Data()
        for entry in unsaved { data += try encoder.encode(entry); data.append(UInt8(ascii: "\n")) }
        if !FileManager.default.fileExists(atPath: journalURL.path) {
            FileManager.default.createFile(atPath: journalURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        let handle = try FileHandle(forWritingTo: journalURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
        try handle.synchronize()
        journalLines += unsaved.count
        unsaved = []
        if journalLines > 2000 + 2 * (remote.count + synced.count) { try compact() }
    }

    private func compact() throws {
        let snapshot = Snapshot(cursor: cursor, remote: Array(remote.values),
                                synced: synced.map { Synced(id: $0.key, node: $0.value) }, pending: pending)
        try encoder.encode(snapshot).write(to: snapshotURL, options: .atomic)
        // If this is interrupted, replaying the journal gives the same state.
        try? FileManager.default.removeItem(at: journalURL)
        journalLines = 0
    }
}
