import Foundation

/// One entry of a folder listing, with its iCloud state.
public struct FileEntry: Identifiable, Hashable, Sendable {
    public enum CloudState: String, Sendable {
        /// A local file, or a cloud file that is on the device and current.
        case local
        /// In iCloud only: opening it downloads it first.
        case notDownloaded
        case downloading
    }

    public var id: URL { url }
    /// The real item (for a legacy `.name.icloud` placeholder, the name it stands for).
    public var url: URL
    public var name: String
    public var isDirectory: Bool
    public var kind: FileKind
    public var modified: Date?
    public var size: Int64?
    public var cloud: CloudState

    public init(url: URL, name: String, isDirectory: Bool, kind: FileKind, modified: Date?, size: Int64?, cloud: CloudState) {
        self.url = url
        self.name = name
        self.isDirectory = isDirectory
        self.kind = kind
        self.modified = modified
        self.size = size
        self.cloud = cloud
    }
}

public enum FileSort: String, CaseIterable, Codable, Sendable {
    case name, modified, kind

    public var title: String {
        switch self {
        case .name: "Name"
        case .modified: "Date Modified"
        case .kind: "Kind"
        }
    }

    /// Folders first, then by the key; names compare like the Finder.
    public func sorted(_ entries: [FileEntry]) -> [FileEntry] {
        entries.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            switch self {
            case .name: break
            case .modified:
                let (x, y) = (a.modified ?? .distantPast, b.modified ?? .distantPast)
                if x != y { return x > y }
            case .kind:
                if a.kind != b.kind { return a.kind.rawValue < b.kind.rawValue }
            }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }
}

/// File reads, writes and management through `NSFileCoordinator`, so iCloud
/// Drive (and any other app with the file open) sees consistent changes, and
/// a coordinated read of a cloud-only file downloads it first. Every call
/// blocks: run them off the main thread.
public enum CoordinatedFiles {
    public struct Failure: Error, LocalizedError, Equatable {
        public let message: String
        public init(_ message: String) { self.message = message }
        public var errorDescription: String? { message }
    }

    /// A write refused because the file changed since it was read.
    public struct Conflict: Error, LocalizedError, Equatable {
        public let name: String
        public var errorDescription: String? { "\(name) changed on disk since it was read." }
    }

    static let listingKeys: [URLResourceKey] = [
        .isDirectoryKey, .isPackageKey, .contentModificationDateKey, .fileSizeKey,
        .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsDownloadingKey,
    ]

    /// The folder's visible items, unsorted. Legacy iCloud placeholders
    /// (`.Name.ext.icloud`) list under the name they stand for.
    public static func list(_ folder: URL) throws -> [FileEntry] {
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: listingKeys, options: [])
        var entries: [String: FileEntry] = [:]
        for url in urls {
            let raw = url.lastPathComponent
            if raw.hasPrefix(".") {
                // `.Name.ext.icloud`: a file that isn't downloaded (older iOS).
                guard raw.hasSuffix(".icloud"), raw.count > 8 else { continue }
                let name = String(raw.dropFirst().dropLast(7))
                let real = folder.appendingPathComponent(name)
                if entries[name] == nil {
                    entries[name] = FileEntry(url: real, name: name, isDirectory: false, kind: FileKind.classify(real, isDirectory: false),
                                              modified: nil, size: nil, cloud: .notDownloaded)
                }
                continue
            }
            let values = try? url.resourceValues(forKeys: Set(listingKeys))
            let isDirectory = values?.isDirectory == true && values?.isPackage != true
            entries[raw] = FileEntry(url: url, name: raw, isDirectory: isDirectory,
                                     kind: FileKind.classify(url, isDirectory: values?.isDirectory == true),
                                     modified: values?.contentModificationDate,
                                     size: values?.fileSize.map(Int64.init), cloud: cloudState(values))
        }
        return Array(entries.values)
    }

    static func cloudState(_ values: URLResourceValues?) -> FileEntry.CloudState {
        guard let values, values.isUbiquitousItem == true else { return .local }
        if values.ubiquitousItemIsDownloading == true { return .downloading }
        switch values.ubiquitousItemDownloadingStatus {
        case .some(.notDownloaded): return .notDownloaded
        default: return .local
        }
    }

    /// Names under `folder` (recursively, hidden items skipped) containing
    /// `query`, up to `limit`.
    public static func search(_ query: String, in folder: URL, limit: Int = 200) -> [FileEntry] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty, let enumerator = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: listingKeys, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var results: [FileEntry] = []
        while let url = enumerator.nextObject() as? URL, results.count < limit {
            guard url.lastPathComponent.localizedStandardContains(needle) else { continue }
            let values = try? url.resourceValues(forKeys: Set(listingKeys))
            let isDirectory = values?.isDirectory == true && values?.isPackage != true
            results.append(FileEntry(url: url, name: url.lastPathComponent, isDirectory: isDirectory,
                                     kind: FileKind.classify(url, isDirectory: values?.isDirectory == true),
                                     modified: values?.contentModificationDate, size: values?.fileSize.map(Int64.init),
                                     cloud: cloudState(values)))
        }
        return results
    }

    // MARK: Reading and writing

    /// The file's bytes, downloading it from iCloud first if needed.
    public static func read(_ url: URL) throws -> Data {
        var result: Result<Data, Error> = .failure(Failure("Couldn’t read \(url.lastPathComponent)."))
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readURL in
            result = Result { try Data(contentsOf: readURL) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }

    public static func readText(_ url: URL) throws -> String {
        let data = try read(url)
        guard let text = String(data: data, encoding: .utf8) else {
            throw Failure("\(url.lastPathComponent) isn’t UTF-8 text.")
        }
        return text
    }

    /// Makes sure the file is on the device (a coordinated read downloads it);
    /// returns once it is, without loading it into memory.
    public static func ensureDownloaded(_ url: URL) throws {
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [.withoutChanges], error: &coordinationError) { _ in }
        if let coordinationError { throw coordinationError }
    }

    /// Writes `data` atomically. With `expected`, refuses (and writes nothing)
    /// when the file on disk no longer holds those bytes: someone else
    /// changed it since it was read.
    public static func write(_ data: Data, to url: URL, expected: Data? = nil, presenter: NSFilePresenter? = nil) throws {
        var failure: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: presenter).coordinate(writingItemAt: url, options: [.forReplacing], error: &coordinationError) { writeURL in
            do {
                if let expected {
                    let current = try? Data(contentsOf: writeURL)
                    guard current == expected else {
                        failure = Conflict(name: url.lastPathComponent)
                        return
                    }
                }
                try FileManager.default.createDirectory(at: writeURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: writeURL, options: .atomic)
            } catch {
                failure = error
            }
        }
        if let coordinationError { throw coordinationError }
        if let failure { throw failure }
    }

    // MARK: Managing

    /// A new empty file or folder named `name` in `folder`; never overwrites.
    @discardableResult
    public static func create(named name: String, in folder: URL, directory: Bool, markdown: Bool = false) throws -> URL {
        var name = try FileNames.validated(name)
        if markdown && !FileKind.markdownExtensions.contains((name as NSString).pathExtension.lowercased()) { name += ".md" }
        let url = folder.appendingPathComponent(name, isDirectory: directory)
        guard !exists(url) else { throw Failure("“\(name)” already exists.") }
        var failure: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [], error: &coordinationError) { writeURL in
            do {
                if directory {
                    try FileManager.default.createDirectory(at: writeURL, withIntermediateDirectories: false)
                } else {
                    try Data().write(to: writeURL, options: .withoutOverwriting)
                }
            } catch { failure = error }
        }
        if let coordinationError { throw coordinationError }
        if let failure { throw failure }
        return url
    }

    /// Moves (or renames) `source` to `destination`; refuses to replace anything.
    public static func move(_ source: URL, to destination: URL) throws {
        guard !exists(destination) else { throw Failure("“\(destination.lastPathComponent)” already exists there.") }
        let folder = source.standardizedFileURL.path
        guard !(destination.standardizedFileURL.path + "/").hasPrefix(folder + "/") else {
            throw Failure("A folder can’t be moved into itself.")
        }
        var failure: Error?
        var coordinationError: NSError?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(writingItemAt: source, options: [.forMoving], writingItemAt: destination, options: [.forReplacing],
                               error: &coordinationError) { from, to in
            do {
                coordinator.item(at: from, willMoveTo: to)
                try FileManager.default.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            } catch { failure = error }
        }
        if let coordinationError { throw coordinationError }
        if let failure { throw failure }
    }

    public static func rename(_ url: URL, to name: String) throws -> URL {
        let name = try FileNames.validated(name)
        let destination = url.deletingLastPathComponent().appendingPathComponent(name)
        if destination.lastPathComponent == url.lastPathComponent { return url }
        // Case-only renames on a case-insensitive volume: go through a temporary name.
        if destination.lastPathComponent.lowercased() == url.lastPathComponent.lowercased() {
            let temporary = url.deletingLastPathComponent().appendingPathComponent(".rename-\(UUID().uuidString)")
            try move(url, to: temporary)
            try move(temporary, to: destination)
            return destination
        }
        try move(url, to: destination)
        return destination
    }

    /// Deletes `url` (moving it to the Trash / Recently Deleted when the
    /// volume supports it). The caller confirms with the user first.
    public static func delete(_ url: URL) throws {
        var failure: Error?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: [.forDeleting], error: &coordinationError) { target in
            do {
                do {
                    try FileManager.default.trashItem(at: target, resultingItemURL: nil)
                } catch {
                    try FileManager.default.removeItem(at: target)
                }
            } catch { failure = error }
        }
        if let coordinationError { throw coordinationError }
        if let failure { throw failure }
    }

    /// Exists, including as a dangling link or an iCloud placeholder.
    public static func exists(_ url: URL) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 { return true }
        let placeholder = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).icloud")
        return FileManager.default.fileExists(atPath: placeholder.path)
    }
}

/// File and folder names a person types.
public enum FileNames {
    /// Trimmed, or a `Failure` explaining what's wrong (as on the Mac:
    /// visible names without slashes or colons).
    public static func validated(_ raw: String) throws -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains(":"), !name.contains("\0"),
              !name.hasPrefix(".") else {
            throw CoordinatedFiles.Failure("Enter a visible file or folder name without slashes or colons.")
        }
        guard name.utf8.count <= 255 else { throw CoordinatedFiles.Failure("That name is too long.") }
        return name
    }

    /// "Untitled.md", "Untitled 2.md", … the first that's free in `folder`.
    public static func available(_ base: String, extension ext: String?, in folder: URL) -> String {
        func name(_ n: Int) -> String {
            let stem = n == 1 ? base : "\(base) \(n)"
            return ext.map { "\(stem).\($0)" } ?? stem
        }
        var n = 1
        while CoordinatedFiles.exists(folder.appendingPathComponent(name(n))) { n += 1 }
        return name(n)
    }
}
