import Foundation

/// Watches a file or folder through file coordination (`NSFilePresenter`):
/// edits by iCloud, other apps, or this app's agents call `onChange` on
/// the main queue. Keep a strong reference while watching; `stop()` (or
/// deinit) unregisters.
final class FilePresenter: NSObject, NSFilePresenter, @unchecked Sendable {
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        return queue
    }()
    private let onChange: @MainActor () -> Void
    private var registered = false

    init(url: URL, onChange: @escaping @MainActor () -> Void) {
        presentedItemURL = url
        self.onChange = onChange
        super.init()
        NSFileCoordinator.addFilePresenter(self)
        registered = true
    }

    func stop() {
        guard registered else { return }
        registered = false
        NSFileCoordinator.removeFilePresenter(self)
    }

    deinit { stop() }

    private func changed() {
        let onChange = onChange
        DispatchQueue.main.async { MainActor.assumeIsolated { onChange() } }
    }

    func presentedItemDidChange() { changed() }
    func presentedSubitemDidChange(at url: URL) { changed() }
    func presentedSubitemDidAppear(at url: URL) { changed() }
    func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) { changed() }
    func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping (Error?) -> Void) {
        changed()
        completionHandler(nil)
    }
    func presentedItemDidMove(to newURL: URL) { changed() }
}
