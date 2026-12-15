import Foundation

/// The folder an agent (or any tool acting for the user) may touch, and the
/// one place that turns a model-supplied path into a URL inside it.
///
/// Rules: paths are relative to `root` ("notes/a.md", "./a.md", "." for the
/// root itself); an absolute path is accepted only when it already lies
/// inside the root. `..` is resolved lexically and then every symlink on the
/// way is resolved (through the deepest part that exists), so neither
/// `../x`, `a/../../x`, `~/x`, nor a symlink pointing out of the folder can
/// reach anything outside it. Adapted from the Mac's `AgentTools.resolve`
/// and `NoteTableTools.checkInside`.
public struct FileScope: Sendable, Hashable {
    public let root: URL

    public init(root: URL) {
        self.root = root.standardizedFileURL
    }

    public struct Escape: Error, Equatable, LocalizedError, Sendable {
        public let path: String
        public let reason: String
        public var errorDescription: String? { "\(path) \(reason)" }
    }

    /// The URL for `raw`, guaranteed inside the root (or the root itself
    /// when `allowRoot`). Throws `Escape` otherwise.
    public func resolve(_ raw: String, allowRoot: Bool = true) throws -> URL {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.contains("\0") else { throw Escape(path: raw, reason: "contains a NUL character.") }
        if trimmed.hasPrefix("~") { throw Escape(path: raw, reason: "is outside the folder (paths are relative to it).") }
        let candidate: URL
        if trimmed.hasPrefix("/") {
            candidate = URL(fileURLWithPath: trimmed)
        } else if let url = URL(string: trimmed), let scheme = url.scheme, scheme.count > 1 {
            guard url.isFileURL else { throw Escape(path: raw, reason: "is not a path in the folder.") }
            candidate = url
        } else {
            let relative = trimmed.isEmpty ? "." : trimmed
            candidate = root.appendingPathComponent(relative)
        }
        let lexical = Self.lexicallyNormalized(candidate.path)
        let rootLexical = Self.lexicallyNormalized(root.path)
        // A lexical escape ("a/../../x") is refused before touching the disk.
        guard Self.contains(lexical, in: rootLexical, allowEqual: true) else {
            throw Escape(path: raw, reason: "is outside the folder.")
        }
        let resolved = Self.resolvingExistingSymlinks(lexical)
        let rootResolved = Self.resolvingExistingSymlinks(rootLexical)
        guard Self.contains(resolved, in: rootResolved, allowEqual: allowRoot) else {
            if resolved == rootResolved { throw Escape(path: raw, reason: "is the folder itself.") }
            throw Escape(path: raw, reason: "is outside the folder (through a link).")
        }
        return URL(fileURLWithPath: lexical)
    }

    /// Whether `url` lies inside the root (after resolving links).
    public func contains(_ url: URL) -> Bool {
        (try? resolve(url.path)) != nil
    }

    /// `url` relative to the root ("." for the root), for display and tools.
    public func relativePath(of url: URL) -> String {
        let path = Self.lexicallyNormalized(url.standardizedFileURL.path)
        for base in [Self.lexicallyNormalized(root.path), Self.resolvingExistingSymlinks(Self.lexicallyNormalized(root.path))] {
            if path == base { return "." }
            if path.hasPrefix(base + "/") { return String(path.dropFirst(base.count + 1)) }
        }
        let resolved = Self.resolvingExistingSymlinks(path)
        let base = Self.resolvingExistingSymlinks(Self.lexicallyNormalized(root.path))
        if resolved == base { return "." }
        if resolved.hasPrefix(base + "/") { return String(resolved.dropFirst(base.count + 1)) }
        return url.lastPathComponent
    }

    // MARK: Path arithmetic

    /// `.` and `..` removed without touching the disk; `..` above `/` stays at `/`.
    static func lexicallyNormalized(_ path: String) -> String {
        var parts: [Substring] = []
        for part in path.split(separator: "/", omittingEmptySubsequences: true) {
            if part == "." { continue }
            if part == ".." { if !parts.isEmpty { parts.removeLast() }; continue }
            parts.append(part)
        }
        return "/" + parts.joined(separator: "/")
    }

    static func contains(_ path: String, in base: String, allowEqual: Bool) -> Bool {
        if path == base { return allowEqual }
        return path.hasPrefix(base == "/" ? "/" : base + "/")
    }

    /// Resolves symlinks through the deepest existing ancestor, then appends
    /// the parts that don't exist yet (a file about to be created).
    /// A dangling link (one whose target is missing) can't be followed safely,
    /// so it resolves to a path no root contains.
    static func resolvingExistingSymlinks(_ path: String) -> String {
        var existing = path
        var missing: [String] = []
        var info = stat()
        // lstat, so a dangling link counts as existing (and then fails realpath).
        while existing != "/" && lstat(existing, &info) != 0 {
            missing.insert((existing as NSString).lastPathComponent, at: 0)
            existing = (existing as NSString).deletingLastPathComponent
        }
        guard let real = realpath(existing, nil) else { return unresolvable }
        var resolved = String(cString: real)
        free(real)
        for part in missing { resolved = (resolved as NSString).appendingPathComponent(part) }
        return lexicallyNormalized(resolved)
    }

    static let unresolvable = "/\u{0}unresolvable"
}
