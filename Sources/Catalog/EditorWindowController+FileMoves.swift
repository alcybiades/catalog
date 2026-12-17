import AppKit

/// Files moved by a drop on the sidebar (FolderSidebar+Drop.swift): open
/// notes save to their old path first, then every window's tabs follow
/// them to the new one, as a title rename does.
extension EditorWindowController {
    func connectSidebarDrops() {
        sidebar.onWillTransfer = { [weak self] _ in
            guard let self else { return }
            (self.app?.controllers ?? [self]).forEach { $0.flushAutosave() }
        }
        sidebar.onItemsMoved = { [weak self] moves in
            guard let self else { return }
            (self.app?.controllers ?? [self]).forEach { $0.followMovedFiles(moves) }
        }
    }

    /// Points tabs whose file (or a folder above it) moved at the new path.
    func followMovedFiles(_ moves: [(from: URL, to: URL)]) {
        var changed = false
        for doc in documents {
            guard let url = doc.url, let moved = SidebarDrop.relocated(url, by: moves) else { continue }
            doc.url = moved
            app?.recentFileRenamed(from: url, to: moved)
            changed = true
        }
        workspace?.refreshIndex()
        if changed { refreshChrome() }
    }
}
