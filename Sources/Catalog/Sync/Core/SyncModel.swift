import Foundation

// Sync's shared vocabulary (see docs/sync.md). Everything in this folder uses
// Foundation only, so it also builds and is tested on Linux (`make test-sync`).

/// Where a file or folder sits: its parent folder's id (nil: the workspace's
/// root) and its name. Paths are always derived from these.
struct SyncPlace: Codable, Hashable {
    var parent: UUID?
    var name: String

    /// What must be unique among a folder's live items.
    struct Key: Hashable { let parent: UUID?; let name: String }
    var key: Key { Key(parent: parent, name: SyncNames.comparison(name)) }
}

enum SyncNodeKind: String, Codable { case file, folder }

/// A file's contents, by SHA-256 (lowercase hex).
struct SyncContent: Codable, Hashable {
    var hash: String
    var size: Int64
}

/// A file or folder as the server last described it.
struct RemoteNode: Codable, Equatable {
    var id: UUID
    var place: SyncPlace
    var kind: SyncNodeKind
    var version: UUID?
    var content: SyncContent?
    var deleted: Bool
}

/// What this device and the server last agreed on for an item that is on
/// this disk: the base for telling a local change from a remote one.
struct SyncedNode: Codable, Equatable {
    var place: SyncPlace
    var kind: SyncNodeKind
    var version: UUID?
    var content: SyncContent?
    var stamp: FileStamp
}

/// An item found on this disk by a scan.
struct LocalNode: Equatable {
    var place: SyncPlace
    var kind: SyncNodeKind
    var content: SyncContent?
    var stamp: FileStamp
}

/// Enough of `stat` to tell that a file hasn't changed since it was hashed.
struct FileStamp: Codable, Equatable {
    var inode: UInt64
    var size: Int64
    /// Nanoseconds since 1970.
    var modified: Int64
    var changed: Int64

    /// Equal but for the inode change time, which a rename also bumps.
    func sameData(as other: FileStamp) -> Bool {
        inode == other.inode && size == other.size && modified == other.modified
    }
}

/// One change this device asks the server to make.
enum SyncOperation: Codable, Equatable {
    case createFolder(node: UUID, place: SyncPlace)
    case createFile(node: UUID, place: SyncPlace, version: UUID, content: SyncContent)
    /// New contents, edited from version `base`: always the true one, even
    /// when the server has moved on, since it merges from there.
    case save(node: UUID, version: UUID, base: UUID, content: SyncContent)
    case move(node: UUID, place: SyncPlace)
    /// Hides the item, and everything beneath a folder. Nothing is erased.
    case delete(node: UUID)

    var node: UUID {
        switch self {
        case .createFolder(let node, _), .createFile(let node, _, _, _), .save(let node, _, _, _), .move(let node, _), .delete(let node): node
        }
    }
}

/// Changes sent together. The client makes the id, so sending the same set
/// again after a lost reply is never applied twice. A retry must be exactly
/// the same, so everything in it is stored.
struct SyncChangeSet: Codable, Equatable {
    var id: UUID
    /// The last change number this device had taken in when it decided these.
    var basedOn: Int64
    /// RFC 3339, in this device's time zone.
    var clientTime: String
    var operations: [SyncOperation]
}

/// What became of one operation. The server settles conflicts itself, by
/// merging or by keeping both, so there's no failure to handle here.
struct SyncResult: Equatable {
    var status: String
    /// The item it ended up on: another one when an identical item existed.
    var node: UUID
    var version: UUID?

    var wasApplied: Bool { status != "rejected" && status != "kept" }
}

struct SyncChangePage {
    /// The resulting state of each changed item, in change order.
    var nodes: [RemoteNode]
    /// The last change number this page covers.
    var cursor: Int64
    var hasMore: Bool
}

/// What the sync engine needs from a server, for one workspace (`CloudWorkspace`).
protocol SyncServer: Sendable {
    /// The changes after `cursor`, oldest first.
    func changes(after cursor: Int64) async throws -> SyncChangePage
    /// One result per operation, in order.
    func commit(_ set: SyncChangeSet) async throws -> [SyncResult]
    /// Stores a file's contents (doing nothing when the workspace already
    /// has them). Throws `SyncError.contentChanged` when the file no longer
    /// matches `content`.
    func upload(_ content: SyncContent, from file: URL) async throws
    /// Writes contents to `file`, a new file, checked against the hash.
    func download(_ content: SyncContent, to file: URL) async throws
}

enum SyncError: Error, Equatable {
    /// The workspace's folder isn't there (moved, or its disk is unplugged).
    case folderMissing
    /// A folder couldn't be read. Syncing on would mistake its files for deleted ones.
    case unreadable(String)
    /// So many files are gone from the folder that a person should confirm.
    case manyDeletions(Int)
    /// The file changed while it was being handled; try again shortly.
    case contentChanged
    case damagedDownload
    /// Not a failure of this file or that: sign in again.
    case signedOut
    case offline
    /// This account can't open the workspace (any more).
    case noAccess
    /// The server refused the request as wrong, with its code. Nothing in it was applied.
    case refused(String)
    /// The server is having trouble.
    case server(String)
}

enum SyncNames {
    /// Case and Unicode form folded away, as Macs usually compare names.
    static func comparison(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased().precomposedStringWithCanonicalMapping
    }

    /// Whether an item of this name syncs. Hidden items and Office's lock
    /// files stay on the device. The server's names go through this too, so
    /// none can point outside the folder.
    static func syncs(_ name: String) -> Bool {
        !name.isEmpty && !name.hasPrefix(".") && !name.hasPrefix("~$") && name != "Icon\r"
            && !name.utf8.contains(0) && !name.utf8.contains(UInt8(ascii: "/")) && name.utf8.count <= 255
    }

    /// "Hero.md" → "Hero 2.md", or with any other suffix, shortened to fit
    /// a file name. The server numbers names the same way.
    static func suffixed(_ name: String, _ suffix: String) -> String {
        let text = name as NSString
        let ext = text.pathExtension.isEmpty || text.pathExtension.utf8.count > 31 ? "" : "." + text.pathExtension
        var stem = ext.isEmpty ? name : text.deletingPathExtension
        while stem.utf8.count + suffix.utf8.count + ext.utf8.count > 255, !stem.isEmpty { stem.removeLast() }
        return stem + suffix + ext
    }
}

extension UUID {
    /// A time-ordered id (UUIDv7).
    static func timeOrdered(_ date: Date = Date()) -> UUID {
        var bytes = UUID().uuid
        let time = UInt64(max(0, date.timeIntervalSince1970 * 1000))
        bytes.0 = UInt8(truncatingIfNeeded: time >> 40); bytes.1 = UInt8(truncatingIfNeeded: time >> 32)
        bytes.2 = UInt8(truncatingIfNeeded: time >> 24); bytes.3 = UInt8(truncatingIfNeeded: time >> 16)
        bytes.4 = UInt8(truncatingIfNeeded: time >> 8); bytes.5 = UInt8(truncatingIfNeeded: time)
        bytes.6 = 0x70 | (bytes.6 & 0x0F)
        return UUID(uuid: bytes)
    }
}
