import Foundation
import Darwin

/// One folder a connected agent may use, and how.
///
/// Grants are plain folders on purpose: anything that groups folders
/// (workspaces) maps onto a list of these.
struct InboundGrant: Codable, Equatable, Identifiable, Sendable {
    enum Access: String, Codable, Sendable, CaseIterable {
        case readOnly = "read-only"
        case readWrite = "read-write"
    }

    var id = UUID()
    /// The folder's absolute path, as the user picked it.
    var path: String
    var access: Access
}

/// A refusal worded for the agent: what was wrong and what to do instead.
struct InboundRefusal: Error, Equatable, CustomStringConvertible {
    var message: String
    init(_ message: String) { self.message = message }
    var description: String { message }
}

/// The folders one connection was granted, as repositories an agent
/// addresses by name ("notes/Ideas.md"), and the one place every tool
/// turns an agent's path into a file on disk. See docs/mcp-server.md,
/// "Path security".
///
/// The rules, in order:
/// - A path is `<repo>/<relative path>`: NFC-normalised, `/`-separated, no
///   NUL or control characters, no `.` or `..` components (refused, never
///   interpreted), at most 1024 bytes. A leading `/` is ignored, so nothing
///   is ever read as an absolute path on this Mac.
/// - Hidden entries (a name starting with `.`, or the hidden file flag) and
///   agent data (`agent-memories`) inside a repository are refused, in the
///   name given and in the name on disk (so `AGENT-MEMORIES` on a
///   case-insensitive volume is refused too). Granting such a folder itself
///   makes it a repository and so shares it.
/// - The path is walked one component at a time from the repository's
///   canonical root (`realpath`, so `/var` → `/private/var`, case and
///   Unicode normalisation as stored). A symlink is followed for reads only
///   if its target, canonicalised, is still inside the root (compared byte
///   for byte, so canonically-equivalent but different names never match);
///   writes refuse every symlink on the way.
/// - Writes need a read-write grant, refuse the repository root itself, and
///   refuse a file with more than one hard link (it may alias a file
///   elsewhere).
struct InboundScope: Sendable {
    struct Repo: Sendable, Equatable {
        /// What the agent calls it: the folder's name, made unique.
        var name: String
        /// Canonical (`realpath`) path of the folder; empty when it's gone.
        var root: String
        var access: InboundGrant.Access
        var grantID: UUID
        var exists: Bool { !root.isEmpty }
    }

    enum Intent: Sendable { case read, write }

    /// A path resolved inside a repository.
    struct Resolved: Sendable, Equatable {
        var repo: Repo
        /// Components under the root (as on disk where they exist).
        var components: [String]
        /// Canonical absolute path (where it exists, symlinks resolved for reads).
        var path: String
        var exists: Bool
        var isDirectory: Bool

        var url: URL { URL(fileURLWithPath: path, isDirectory: isDirectory) }
        var isRoot: Bool { components.isEmpty }
        /// How the agent sees it: `repo/relative/path`.
        var display: String { ([repo.name] + components).joined(separator: "/") }
        var parentPath: String { (path as NSString).deletingLastPathComponent }
    }

    let repos: [Repo]

    static let maxPathBytes = 1024
    static let agentDataNames: Set<String> = ["agent-memories"]

    init(grants: [InboundGrant]) {
        var taken: Set<String> = []
        var repos: [Repo] = []
        for grant in grants {
            let root = Self.canonical(grant.path) ?? ""
            // The filesystem root is never a repository.
            let usable = root == "/" ? "" : root
            var base = (grant.path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping
            if base.isEmpty || base == "/" || base == "." || base == ".." { base = "folder" }
            var name = base
            var suffix = 2
            while taken.contains(name.lowercased()) { name = "\(base)-\(suffix)"; suffix += 1 }
            taken.insert(name.lowercased())
            repos.append(Repo(name: name, root: usable, access: grant.access, grantID: grant.id))
        }
        self.repos = repos
    }

    func repo(named name: String) -> Repo? {
        let wanted = name.precomposedStringWithCanonicalMapping.lowercased()
        return repos.first { $0.name.lowercased() == wanted }
    }

    var repoNames: String { repos.map(\.name).joined(separator: ", ") }

    // MARK: Resolving

    func resolve(_ raw: String, for intent: Intent) throws -> Resolved {
        let components = try Self.split(raw)
        guard let first = components.first else {
            throw InboundRefusal("Give a path that starts with a repository name (\(repoNames.isEmpty ? "none are shared" : repoNames)), e.g. \"\(repos.first?.name ?? "notes")/file.md\". Call repos_list to see them.")
        }
        guard let repo = repo(named: first) else {
            throw InboundRefusal("No repository named “\(first)”. Paths start with one of: \(repoNames.isEmpty ? "(none shared)" : repoNames). Call repos_list.")
        }
        guard repo.exists else {
            throw InboundRefusal("The folder behind “\(repo.name)” is missing on this Mac (moved or deleted). Ask the user to update the connection.")
        }
        if intent == .write, repo.access != .readWrite {
            throw InboundRefusal("“\(repo.name)” is shared read-only; this connection can't change anything in it.")
        }
        let rest = Array(components.dropFirst())
        for name in rest { try Self.checkVisible(name, display: ([repo.name] + rest).joined(separator: "/")) }

        var current = repo.root
        var onDisk: [String] = []
        var exists = true
        var isDirectory = true
        for (index, name) in rest.enumerated() {
            let candidate = current + "/" + name
            var info = stat()
            if lstat(candidate, &info) != 0 {
                let code = errno
                guard code == ENOENT else {
                    if code == ENOTDIR { throw InboundRefusal("\(([repo.name] + onDisk).joined(separator: "/")) is a file, not a folder.") }
                    throw InboundRefusal("Can't reach \(([repo.name] + rest.prefix(index + 1)).joined(separator: "/")): \(String(cString: strerror(code))).")
                }
                // The rest doesn't exist yet (writes may create it).
                exists = false
                isDirectory = false
                onDisk += rest[index...]
                current = ([current] + rest[index...]).joined(separator: "/")
                break
            }
            let isLast = index == rest.count - 1
            if (info.st_mode & S_IFMT) == S_IFLNK {
                let shown = ([repo.name] + onDisk + [name]).joined(separator: "/")
                guard intent == .read else {
                    throw InboundRefusal("\(shown) is a symbolic link; writes never go through links. Use the real path.")
                }
                guard let target = Self.canonical(candidate) else {
                    throw InboundRefusal("\(shown) is a broken symbolic link.")
                }
                guard Self.isInside(target, root: repo.root) else {
                    throw InboundRefusal("\(shown) is a symbolic link to somewhere outside “\(repo.name)”; it isn't shared.")
                }
                // Continue from where it points, re-checked like any path.
                current = target
                onDisk = Self.relative(target, root: repo.root)
                for part in onDisk { try Self.checkVisible(part, display: shown) }
                var targetInfo = stat()
                guard stat(target, &targetInfo) == 0 else { throw InboundRefusal("\(shown) can't be read.") }
                isDirectory = (targetInfo.st_mode & S_IFMT) == S_IFDIR
                if !isLast, !isDirectory { throw InboundRefusal("\(shown) is a file, not a folder.") }
                continue
            }
            if info.st_flags & UInt32(UF_HIDDEN) != 0 {
                throw InboundRefusal("\(([repo.name] + onDisk + [name]).joined(separator: "/")) is hidden and isn't shared.")
            }
            isDirectory = (info.st_mode & S_IFMT) == S_IFDIR
            current = candidate
            onDisk.append(name)
            if !isLast, !isDirectory {
                throw InboundRefusal("\(([repo.name] + onDisk).joined(separator: "/")) is a file, not a folder.")
            }
        }

        if exists {
            // Belt and braces: the canonical form (real case, stored Unicode
            // form, no links) must still be inside and visible.
            guard let canonical = Self.canonical(current), Self.isInside(canonical, root: repo.root) else {
                throw InboundRefusal("\(([repo.name] + rest).joined(separator: "/")) resolves outside “\(repo.name)”; it isn't shared.")
            }
            let parts = Self.relative(canonical, root: repo.root)
            for part in parts { try Self.checkVisible(part, display: ([repo.name] + parts).joined(separator: "/")) }
            current = canonical
            onDisk = parts
            if intent == .write, !isDirectory {
                var info = stat()
                if lstat(current, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink > 1 {
                    throw InboundRefusal("\(([repo.name] + parts).joined(separator: "/")) has other hard links (it may be the same file as one outside the repository), so it can't be changed through this connection.")
                }
            }
        } else {
            // The deepest existing ancestor must be inside too.
            let ancestor = Self.deepestExisting(current)
            guard let canonical = Self.canonical(ancestor), Self.isInside(canonical, root: repo.root) else {
                throw InboundRefusal("\(([repo.name] + rest).joined(separator: "/")) is outside “\(repo.name)”.")
            }
            // The existing part as stored on disk, then the new names.
            let missing = Array(current.utf8.dropFirst(ancestor.utf8.count))
            current = canonical + String(decoding: missing, as: UTF8.self)
            onDisk = Self.relative(current, root: repo.root)
            for part in onDisk { try Self.checkVisible(part, display: ([repo.name] + onDisk).joined(separator: "/")) }
        }
        return Resolved(repo: repo, components: onDisk, path: current, exists: exists, isDirectory: exists && isDirectory)
    }

    /// Right before a write: the parent is still the folder that was checked
    /// (no link swapped in since), so the write lands inside the root.
    func revalidateParent(of resolved: Resolved) throws {
        let parent = resolved.parentPath
        guard let canonical = Self.canonical(parent), canonical == parent, Self.isInside(canonical, root: resolved.repo.root) else {
            throw InboundRefusal("The folder holding \(resolved.display) changed while the change was being made. Try again.")
        }
    }

    // MARK: Pieces (static, for tests)

    /// The path's components: NFC, no empties, no `.`/`..`, no control characters.
    static func split(_ raw: String) throws -> [String] {
        let text = raw.precomposedStringWithCanonicalMapping
        guard text.utf8.count <= maxPathBytes else { throw InboundRefusal("That path is too long (over \(maxPathBytes) bytes).") }
        if text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F }) {
            throw InboundRefusal("Paths can't contain control characters or NUL.")
        }
        let parts = text.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        for part in parts {
            if part == "." || part == ".." {
                throw InboundRefusal("Paths can't contain “.” or “..”; give the path from the repository name down, e.g. notes/folder/file.md.")
            }
            if part.utf8.count > 255 { throw InboundRefusal("A name in that path is longer than 255 bytes.") }
        }
        return parts
    }

    /// Hidden names and agent data aren't shared.
    static func checkVisible(_ name: String, display: String) throws {
        if isHiddenName(name) {
            throw InboundRefusal("\(display) is hidden or agent data (names starting with “.” and agent-memories aren't shared).")
        }
    }

    static func isHiddenName(_ name: String) -> Bool {
        name.hasPrefix(".") || agentDataNames.contains(name.precomposedStringWithCanonicalMapping.lowercased())
    }

    /// `realpath`: symlinks resolved, `/var` → `/private/var`, the case and
    /// Unicode form as stored. Nil when it doesn't exist.
    static func canonical(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// Byte-wise containment on canonical paths: `root` itself or below it.
    /// (Swift's `==`/`hasPrefix` treat NFC and NFD as equal, which on a
    /// normalisation-sensitive volume are different folders.)
    static func isInside(_ path: String, root: String) -> Bool {
        let p = Array(path.utf8), r = Array(root.utf8)
        guard !r.isEmpty else { return false }
        if p == r { return true }
        let base = r.last == UInt8(ascii: "/") ? r : r + [UInt8(ascii: "/")]
        return p.count > base.count && Array(p.prefix(base.count)) == base
    }

    static func relative(_ path: String, root: String) -> [String] {
        let p = Array(path.utf8), r = Array(root.utf8)
        guard p.count > r.count else { return [] }
        let rest = String(decoding: p[(r.count)...], as: UTF8.self)
        return rest.split(separator: "/").map(String.init)
    }

    static func deepestExisting(_ path: String) -> String {
        var current = path
        while !current.isEmpty, current != "/" {
            var info = stat()
            if lstat(current, &info) == 0 { return current }
            current = (current as NSString).deletingLastPathComponent
        }
        return "/"
    }
}
