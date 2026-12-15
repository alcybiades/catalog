import Foundation
import CatalogCore

/// The folder the user picked (typically in iCloud Drive), kept across
/// launches as a security-scoped bookmark. Everything the app and its
/// agents touch lives inside it (`scope`).
@MainActor @Observable
final class FolderStore {
    private(set) var root: URL?
    private(set) var problem: String?
    private let defaults: UserDefaults
    private static let bookmarkKey = "folderBookmark"
    private var accessing: URL?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    var scope: FileScope? { root.map(FileScope.init(root:)) }
    var name: String { root?.lastPathComponent ?? "Files" }

    /// Reopens the saved folder, if any.
    func restore() {
        guard let data = defaults.data(forKey: Self.bookmarkKey) else { return }
        var stale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            open(url)
            if stale, root != nil { saveBookmark(for: url) }
        } catch {
            problem = "The folder you picked earlier can’t be found. Choose it again."
            defaults.removeObject(forKey: Self.bookmarkKey)
        }
    }

    /// A folder from the document picker: start access and remember it.
    func adopt(_ url: URL) {
        open(url)
        if root != nil { saveBookmark(for: url) }
    }

    /// Uses `url` without a bookmark (test fixtures).
    func useWithoutBookmark(_ url: URL) {
        stopAccess()
        root = url.standardizedFileURL
        problem = nil
    }

    func forget() {
        stopAccess()
        root = nil
        defaults.removeObject(forKey: Self.bookmarkKey)
    }

    private func open(_ url: URL) {
        stopAccess()
        // Picker URLs (and bookmarks resolved from them) are security scoped.
        if url.startAccessingSecurityScopedResource() { accessing = url }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            problem = "“\(url.lastPathComponent)” isn’t available. Choose the folder again."
            stopAccess()
            root = nil
            return
        }
        root = url.standardizedFileURL
        problem = nil
    }

    private func saveBookmark(for url: URL) {
        if let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
            defaults.set(data, forKey: Self.bookmarkKey)
        }
    }

    private func stopAccess() {
        accessing?.stopAccessingSecurityScopedResource()
        accessing = nil
    }
}
