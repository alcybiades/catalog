import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A synced folder on this disk: scanning it, and changing it without ever
/// overwriting or losing something that wasn't already on the server.
struct SyncDisk: Sendable {
    let root: URL
    /// Takes a file or folder the server says was deleted: the Trash in the
    /// app, a folder in tests. Never erases.
    let dispose: @Sendable (URL) throws -> Void

    struct Entry {
        var name: String
        var isFolder: Bool
        var stamp: FileStamp
    }

    /// Downloads land here (hidden, so it never syncs) and are then moved
    /// into place in one step.
    var incoming: URL { root.appendingPathComponent(".catalog-sync", isDirectory: true) }

    static func stamp(_ url: URL) -> (stamp: FileStamp, mode: UInt32)? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let modified = info.st_mtimespec, changed = info.st_ctimespec
        #else
        let modified = info.st_mtim, changed = info.st_ctim
        #endif
        func nanoseconds(_ t: timespec) -> Int64 { Int64(t.tv_sec) * 1_000_000_000 + Int64(t.tv_nsec) }
        return (FileStamp(inode: UInt64(info.st_ino), size: Int64(info.st_size), modified: nanoseconds(modified), changed: nanoseconds(changed)),
                UInt32(info.st_mode))
    }

    private static func isFolder(_ mode: UInt32) -> Bool { mode & UInt32(S_IFMT) == UInt32(S_IFDIR) }
    private static func isFile(_ mode: UInt32) -> Bool { mode & UInt32(S_IFMT) == UInt32(S_IFREG) }

    func checkRoot() throws {
        guard let (_, mode) = Self.stamp(root.resolvingSymlinksInPath()), Self.isFolder(mode) else { throw SyncError.folderMissing }
    }

    /// The syncable files and folders directly in `folder`. Symbolic links
    /// aren't followed or synced.
    func list(_ folder: URL) throws -> [Entry] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: folder.path) } catch {
            throw SyncError.unreadable(folder.lastPathComponent)
        }
        return names.sorted().compactMap { name in
            guard SyncNames.syncs(name), let (stamp, mode) = Self.stamp(folder.appendingPathComponent(name)),
                  Self.isFolder(mode) || Self.isFile(mode) else { return nil }
            return Entry(name: name, isFolder: Self.isFolder(mode), stamp: stamp)
        }
    }

    func makeFolder(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
    }

    /// Moves within the folder, never onto something else.
    func move(_ from: URL, to: URL) throws {
        if let there = Self.stamp(to), there.stamp.inode != Self.stamp(from)?.stamp.inode { throw SyncError.contentChanged }
        guard rename(from.path, to.path) == 0 else { throw Self.posixError(from) }
    }

    func newIncomingFile() throws -> URL {
        try FileManager.default.createDirectory(at: incoming, withIntermediateDirectories: true)
        return incoming.appendingPathComponent(UUID().uuidString)
    }

    /// Clears downloads left by an interrupted run.
    func clearIncoming() { try? FileManager.default.removeItem(at: incoming) }

    /// Puts a finished download at `url`: a new file when `replacing` is
    /// nil, else over exactly the file last scanned. If anything else is
    /// there by now, nothing happens and it throws.
    func place(_ file: URL, at url: URL, replacing expected: FileStamp?) throws {
        guard let expected else {
            // link() fails if the name is taken, however late it was taken.
            if link(file.path, url.path) == 0 { unlink(file.path); return }
            if errno == EEXIST { throw SyncError.contentChanged }
            // A disk without hard links (exFAT).
            guard Self.stamp(url) == nil else { throw SyncError.contentChanged }
            guard rename(file.path, url.path) == 0 else { throw Self.posixError(url) }
            return
        }
        guard let (now, mode) = Self.stamp(url), now.sameData(as: expected) else { throw SyncError.contentChanged }
        chmod(file.path, mode_t(mode & 0o7777))
        #if canImport(Darwin)
        // Finder tags and the like stay with the file.
        copyfile(url.path, file.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
        #endif
        guard rename(file.path, url.path) == 0 else { throw Self.posixError(url) }
    }

    static func posixError(_ url: URL) -> Error {
        CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path,
                                                 NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(errno))])
    }
}

/// Matches what a scan finds to the ids of what was there before.
struct SyncScan {
    let disk: SyncDisk
    let synced: [UUID: SyncedNode]
    /// The server's live items.
    let remote: [UUID: RemoteNode]

    struct Result {
        var nodes: [UUID: LocalNode] = [:]
        /// Files being written right now. They're left out (or stand as
        /// last agreed) until they hold still.
        var busy: [URL] = []
    }

    /// Contents known without reading the file again, by stamp.
    var hashes: [UInt64: (FileStamp, SyncContent)] = [:]

    mutating func run() throws -> Result {
        try disk.checkRoot()
        // 1. What's there.
        final class Found {
            let entry: SyncDisk.Entry, url: URL
            var children: [Found] = []
            init(_ entry: SyncDisk.Entry, _ url: URL) { self.entry = entry; self.url = url }
        }
        var byInode: [UInt64: [Found]] = [:]
        func walk(_ folder: URL) throws -> [Found] {
            try disk.list(folder).map { entry in
                let found = Found(entry, folder.appendingPathComponent(entry.name, isDirectory: entry.isFolder))
                byInode[entry.stamp.inode, default: []].append(found)
                if entry.isFolder { found.children = try walk(found.url) }
                return found
            }
        }
        let top = try walk(disk.root)

        // 2. Who they are, folders before what's in them. An item is what was
        // at its place, unless its inode says that something else moved there.
        var agreed: [SyncPlace.Key: UUID] = [:], owners: [UInt64: UUID] = [:]
        for (id, node) in synced { agreed[node.place.key] = id; owners[node.stamp.inode] = id }
        var offered: [SyncPlace.Key: UUID] = [:]
        for (id, node) in remote where synced[id] == nil { offered[node.place.key] = id }

        var result = Result()
        var unmatched: [(id: UUID, found: Found)] = []
        var queue: [(found: Found, parent: UUID?)] = top.map { ($0, nil) }
        var index = 0
        while index < queue.count {
            let (found, parent) = queue[index]
            index += 1
            let entry = found.entry, kind: SyncNodeKind = entry.isFolder ? .folder : .file
            let place = SyncPlace(parent: parent, name: entry.name)
            func usable(_ id: UUID?) -> UUID? {
                guard let id, result.nodes[id] == nil, synced[id]?.kind == kind else { return nil }
                return id
            }
            let atPlace = usable(agreed[place.key])
            var mover = usable(owners[entry.stamp.inode])
            if let id = mover, id != atPlace {
                // The same inode in two places is a hard link, not a move;
                // and Linux reuses the inodes of deleted files.
                if byInode[entry.stamp.inode]!.count > 1 { mover = nil }
                #if !canImport(Darwin)
                if kind == .file, synced[id]!.stamp.modified != entry.stamp.modified { mover = nil }
                #endif
            }
            var content: SyncContent?
            if kind == .file {
                content = try? read(found.url, entry.stamp)
                if content == nil {
                    result.busy.append(found.url)
                    // Stands as last agreed, so it isn't taken for deleted.
                    guard let id = mover ?? atPlace, let base = synced[id] else { continue }
                    result.nodes[id] = LocalNode(place: place, kind: kind, content: base.content, stamp: base.stamp)
                    continue
                }
            }
            var id = mover ?? atPlace
            if id == nil, let candidate = offered[place.key], result.nodes[candidate] == nil, let there = remote[candidate],
               there.kind == kind, there.content == content { id = candidate } // The same thing, already on both sides.
            let node = LocalNode(place: place, kind: kind, content: content, stamp: entry.stamp)
            if let id { result.nodes[id] = node } else {
                let new = UUID.timeOrdered()
                result.nodes[new] = node
                if kind == .file { unmatched.append((new, found)) }
                id = new
            }
            for child in found.children { queue.append((child, id)) }
        }

        // 3. Files moved by copying (another disk, git): a file that's gone
        // and a new one with the same contents, when there's one of each.
        var gone: [SyncContent: [UUID]] = [:], arrived: [SyncContent: [UUID]] = [:]
        for (id, node) in synced where node.kind == .file && result.nodes[id] == nil {
            if let content = node.content, content.size > 0 { gone[content, default: []].append(id) }
        }
        for (id, _) in unmatched { if let content = result.nodes[id]?.content { arrived[content, default: []].append(id) } }
        for (content, ids) in gone where ids.count == 1 {
            if let new = arrived[content], new.count == 1 { result.nodes[ids[0]] = result.nodes.removeValue(forKey: new[0]) }
        }
        return result
    }

    /// The file's contents, read only when its stamp isn't known. Throws
    /// when it changes meanwhile.
    private mutating func read(_ url: URL, _ stamp: FileStamp) throws -> SyncContent {
        if let (known, content) = hashes[stamp.inode], known == stamp { return content }
        let content = try SyncHasher.content(of: url)
        guard let after = SyncDisk.stamp(url)?.stamp, after == stamp, content.size == stamp.size else { throw SyncError.contentChanged }
        hashes[stamp.inode] = (stamp, content)
        return content
    }
}
