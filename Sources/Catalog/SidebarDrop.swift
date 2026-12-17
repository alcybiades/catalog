import Foundation

/// Moving or copying files dropped on the file sidebar: where a drop lands,
/// whether it may, the names things get, and the filesystem work. Pure
/// Foundation, so `Support/SidebarDropTests` checks it without a window;
/// `FolderSidebar+Drop.swift` drives it from the outline. See
/// docs/sidebar-drop.md.
enum SidebarDropOperation: String {
    case move, copy
    /// The undo action's name: "Undo Move", "Undo Copy".
    var actionName: String { self == .move ? "Move" : "Copy" }
}

enum SidebarDrop {
    // MARK: Target

    /// The folder a drop lands in. The outline proposes a row (`item`; nil
    /// for empty space or the gap among top-level rows) and either "on" it
    /// or a gap inside it: a folder row and a gap inside a folder both land
    /// in that folder, a file row in its folder, nothing in the root.
    static func destination(proposedItem item: URL?, itemIsDirectory: Bool, root: URL?) -> URL? {
        guard let item else { return root }
        return itemIsDirectory ? item : item.deletingLastPathComponent()
    }

    /// Move unless Option is held or the source doesn't allow it (a drag
    /// source's mask already drops to copy under Option; the flag is a
    /// second check). Nil when the source allows neither.
    static func operation(allowsMove: Bool, allowsCopy: Bool, allowsGeneric: Bool, optionHeld: Bool) -> SidebarDropOperation? {
        if optionHeld && allowsCopy { return .copy }
        if allowsMove || allowsGeneric { return .move }
        return allowsCopy ? .copy : nil
    }

    // MARK: Validity

    enum Refusal: Equatable, Error {
        /// A folder dropped into itself or a folder inside it.
        case intoItself(String)
        /// Every item is already in that folder.
        case alreadyThere
        case notWritable
        case nothingToDrop
    }

    /// The sources worth transferring into `destination`, or why the drop
    /// is refused. Items already in the destination are skipped; an item
    /// inside another dropped folder travels with that folder.
    static func validate(sources: [URL], destination: URL,
                         isWritable: (URL) -> Bool = { FileManager.default.isWritableFile(atPath: $0.path) }) -> Result<[URL], Refusal> {
        guard !sources.isEmpty else { return .failure(.nothingToDrop) }
        let target = canonicalPath(destination)
        var kept: [(url: URL, path: String)] = []
        for source in sources {
            let path = canonicalPath(source)
            if target == path || target.hasPrefix(path + "/") { return .failure(.intoItself(source.lastPathComponent)) }
            if canonicalPath(source.deletingLastPathComponent()) == target { continue }
            if kept.contains(where: { $0.path == path }) { continue }
            kept.append((source, path))
        }
        kept = kept.filter { item in !kept.contains { item.path.hasPrefix($0.path + "/") } }
        guard !kept.isEmpty else { return .failure(.alreadyThere) }
        guard isWritable(destination) else { return .failure(.notWritable) }
        return .success(kept.map(\.url))
    }

    // MARK: Naming

    /// Finder's "keep both" name: "Name 2.md", "Name 3.md"; folders "Name
    /// 2". A trailing number in the name is left alone ("Budget 2024.md"
    /// becomes "Budget 2024 2.md", not 2025). `taken` answers whether a
    /// name is in use (compare case-insensitively: most volumes are).
    static func uniqueName(_ name: String, isDirectory: Bool, taken: (String) -> Bool) -> String {
        guard taken(name) else { return name }
        var base = name, ext = ""
        if !isDirectory {
            let stem = (name as NSString).deletingPathExtension
            let pathExtension = (name as NSString).pathExtension
            if !stem.isEmpty && !pathExtension.isEmpty { base = stem; ext = "." + pathExtension }
        }
        var number = 2
        while true {
            let candidate = "\(base) \(number)\(ext)"
            if !taken(candidate) { return candidate }
            number += 1
        }
    }

    // MARK: Plan

    struct Step: Equatable {
        let source: URL
        let target: URL
        let isDirectory: Bool
    }

    /// Where each source goes in `destination`, never onto an existing
    /// name (including hidden files) nor onto another source's new name.
    static func plan(sources: [URL], destination: URL,
                     exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }) -> [Step] {
        var reserved = Set<String>()
        return sources.map { source in
            var isDirectory: ObjCBool = false
            FileManager.default.fileExists(atPath: source.path, isDirectory: &isDirectory)
            let name = uniqueName(source.lastPathComponent, isDirectory: isDirectory.boolValue) { candidate in
                reserved.contains(candidate.lowercased()) || exists(destination.appendingPathComponent(candidate))
            }
            reserved.insert(name.lowercased())
            return Step(source: source, target: destination.appendingPathComponent(name, isDirectory: isDirectory.boolValue),
                        isDirectory: isDirectory.boolValue)
        }
    }

    // MARK: Paths

    /// The symlink-resolved path, resolving the longest existing ancestor
    /// when the item itself is gone (a moved file's old path).
    static func canonicalPath(_ url: URL) -> String {
        var head = url.standardizedFileURL.path
        var tail: [String] = []
        while head != "/" && !head.isEmpty {
            if let resolved = realpath(head, nil) {
                defer { free(resolved) }
                return ([String(cString: resolved)] + tail.reversed()).joined(separator: "/")
            }
            tail.append((head as NSString).lastPathComponent)
            head = (head as NSString).deletingLastPathComponent
        }
        return url.standardizedFileURL.path
    }

    /// Where `url` is after `moves` (an item moved, or one inside a moved
    /// folder), or nil when none of them touched it.
    static func relocated(_ url: URL, by moves: [(from: URL, to: URL)]) -> URL? {
        let path = canonicalPath(url)
        for move in moves {
            let from = canonicalPath(move.from)
            if path == from { return move.to }
            if path.hasPrefix(from + "/") {
                return move.to.appendingPathComponent(String(path.dropFirst(from.count + 1)))
            }
        }
        return nil
    }
}

/// Carries out a drop's steps. Never overwrites: `FileManager` refuses an
/// existing target, and a cross-volume move removes the source only after
/// the copy fully succeeded.
enum SidebarTransfer {
    struct Failure: Equatable {
        let name: String
        let reason: String
    }
    struct Outcome {
        /// Steps that finished: for a move, the source is gone and the
        /// target holds it; for a copy, the target is a new copy.
        var done: [SidebarDrop.Step] = []
        var failures: [Failure] = []
    }

    static func sameVolume(_ a: URL, _ b: URL) -> Bool {
        let key = URLResourceKey.volumeIdentifierKey
        guard let left = try? a.resourceValues(forKeys: [key]).volumeIdentifier as? NSObject,
              let right = try? b.resourceValues(forKeys: [key]).volumeIdentifier as? NSObject else { return false }
        return left.isEqual(right)
    }

    /// Whether every step is a same-volume rename (instant, so it can run
    /// on the main thread).
    static func isRenameOnly(_ steps: [SidebarDrop.Step], operation: SidebarDropOperation,
                             sameVolume: (URL, URL) -> Bool = SidebarTransfer.sameVolume) -> Bool {
        operation == .move && steps.allSatisfy { sameVolume($0.source, $0.target.deletingLastPathComponent()) }
    }

    static func perform(_ steps: [SidebarDrop.Step], operation: SidebarDropOperation,
                        fileManager: FileManager = .default,
                        sameVolume: (URL, URL) -> Bool = SidebarTransfer.sameVolume) -> Outcome {
        var outcome = Outcome()
        for step in steps {
            let name = step.source.lastPathComponent
            guard fileManager.fileExists(atPath: step.source.path) else {
                outcome.failures.append(Failure(name: name, reason: "It no longer exists.")); continue
            }
            guard !fileManager.fileExists(atPath: step.target.path) else {
                outcome.failures.append(Failure(name: name, reason: "An item named “\(step.target.lastPathComponent)” is already there."))
                continue
            }
            do {
                if operation == .move && sameVolume(step.source, step.target.deletingLastPathComponent()) {
                    try fileManager.moveItem(at: step.source, to: step.target)
                } else {
                    let before = modificationDate(step.source)
                    do {
                        try fileManager.copyItem(at: step.source, to: step.target)
                    } catch {
                        // The target was free before, so anything there is our partial copy.
                        try? fileManager.removeItem(at: step.target)
                        throw error
                    }
                    if operation == .move {
                        guard modificationDate(step.source) == before else {
                            outcome.failures.append(Failure(name: name,
                                reason: "It changed while it was being moved, so the original was kept; the copy is “\(step.target.lastPathComponent)”."))
                            continue
                        }
                        do { try fileManager.removeItem(at: step.source) } catch {
                            outcome.failures.append(Failure(name: name,
                                reason: "It was copied, but the original couldn’t be removed: \(reason(error))"))
                            continue
                        }
                    }
                }
                outcome.done.append(step)
            } catch {
                outcome.failures.append(Failure(name: name, reason: reason(error)))
            }
        }
        return outcome
    }

    /// Undoes a copy: the copies go to the Trash (never deleted outright),
    /// or into `trash` instead when given (test runs, which must never
    /// touch the user's Trash).
    static func trashCopies(_ steps: [SidebarDrop.Step], trash: URL? = nil, fileManager: FileManager = .default) -> Outcome {
        var outcome = Outcome()
        for step in steps {
            do {
                if let trash {
                    try fileManager.createDirectory(at: trash, withIntermediateDirectories: true)
                    let name = SidebarDrop.uniqueName(step.target.lastPathComponent, isDirectory: step.isDirectory) {
                        fileManager.fileExists(atPath: trash.appendingPathComponent($0).path)
                    }
                    try fileManager.moveItem(at: step.target, to: trash.appendingPathComponent(name))
                } else {
                    try fileManager.trashItem(at: step.target, resultingItemURL: nil)
                }
                outcome.done.append(step)
            } catch {
                outcome.failures.append(Failure(name: step.target.lastPathComponent, reason: reason(error)))
            }
        }
        return outcome
    }

    /// The steps that put moved items back where they were.
    static func reversed(_ steps: [SidebarDrop.Step]) -> [SidebarDrop.Step] {
        steps.reversed().map { SidebarDrop.Step(source: $0.target, target: $0.source, isDirectory: $0.isDirectory) }
    }

    private static func modificationDate(_ url: URL) -> Date? {
        try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
    }

    static func reason(_ error: Error) -> String {
        let error = error as NSError
        return error.localizedFailureReason ?? error.localizedDescription
    }
}
