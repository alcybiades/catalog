import AppKit
import UniformTypeIdentifiers

/// The open video editor windows: opening projects and media (the file
/// viewer's Open in Editor button and `.cve` files come here through
/// `VideoEditorLauncher`), one window per project, restoring them at the
/// next launch, and recovery copies of untitled projects.
@MainActor
final class VideoEditorWindows {
    static let shared = VideoEditorWindows()
    static var projectType: UTType { UTType(filenameExtension: ProjectFile.fileExtension, conformingTo: .json) ?? .json }
    private static let sessionKey = "videoEditorWindows"

    private(set) var controllers: [VideoEditorWindowController] = []
    private var restoring = false

    /// Registers the editor with the file viewer and the main window.
    func register() {
        VideoEditorLauncher.handler = { [weak self] url, window in
            self?.open(url, workspace: Self.workspace(of: window))
        }
    }

    private static func workspace(of window: NSWindow?) -> URL? {
        (window?.windowController as? EditorWindowController)?.workspace?.root
            ?? (window?.windowController as? VideoEditorWindowController)?.workspace
    }

    // MARK: Opening

    /// A `.cve` opens (or focuses) its project; media opens in a new untitled project made for it.
    func open(_ url: URL, workspace: URL? = nil, completion: ((VideoEditorWindowController?) -> Void)? = nil) {
        if url.pathExtension.lowercased() == ProjectFile.fileExtension {
            completion?(openProject(url, workspace: workspace))
            return
        }
        Task {
            do {
                let session = try await EditorSession.untitled(with: url)
                let controller = self.show(session, workspace: workspace ?? url.deletingLastPathComponent())
                completion?(controller)
            } catch {
                Self.alert("Couldn't open “\(url.lastPathComponent)” in the video editor", error.localizedDescription)
                completion?(nil)
            }
        }
    }

    @discardableResult
    func openProject(_ url: URL, workspace: URL? = nil, frame: NSRect? = nil) -> VideoEditorWindowController? {
        let path = url.standardizedFileURL.resolvingSymlinksInPath().path
        if let existing = controllers.first(where: { $0.session.fileURL?.standardizedFileURL.resolvingSymlinksInPath().path == path }) {
            existing.window?.makeKeyAndOrderFront(nil)
            return existing
        }
        do {
            let session = try EditorSession.open(url)
            (NSApp.delegate as? AppDelegate)?.addRecentFile(url)
            return show(session, workspace: workspace, frame: frame)
        } catch {
            Self.alert("Couldn't open “\(url.lastPathComponent)”", error.localizedDescription)
            return nil
        }
    }

    /// File > New Video Project: an empty project.
    @discardableResult
    func newProject(workspace: URL? = nil) -> VideoEditorWindowController {
        show(EditorSession(), workspace: workspace)
    }

    @discardableResult
    func show(_ session: EditorSession, workspace: URL?, frame: NSRect? = nil, recoveryID: UUID = UUID(), recovered: Bool = false) -> VideoEditorWindowController {
        let controller = VideoEditorWindowController(session: session, workspace: workspace, recoveryID: recoveryID, recovered: recovered)
        controller.onClose = { [weak self] closed in
            self?.controllers.removeAll { $0 === closed }
            self?.sessionChanged()
        }
        if let frame, frame.width > 200, let window = controller.window {
            let screen = NSScreen.screens.first { $0.frame.intersects(frame) } ?? NSScreen.main
            window.setFrame(screen.map { window.constrainFrameRect(frame, to: $0) } ?? frame, display: false)
        } else if let last = controllers.last?.window, let window = controller.window {
            window.setFrameTopLeftPoint(NSPoint(x: last.frame.minX + 24, y: last.frame.maxY - 24))
        }
        controllers.append(controller)
        controller.showWindow(nil)
        if recovered { controller.updateTitle() }
        sessionChanged()
        return controller
    }

    /// File > Open in an editor window: projects and media.
    func showOpenPanel(from window: NSWindow?, workspace: URL?) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [Self.projectType, .movie, .audio, .image]
        panel.directoryURL = workspace
        let handle: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard response == .OK else { return }
            for url in panel.urls { self?.open(url, workspace: workspace) }
        }
        if let window { panel.beginSheetModal(for: window, completionHandler: handle) } else { handle(panel.runModal()) }
    }

    /// A file the assistant points at, in a main window's tab.
    func openElsewhere(_ url: URL) {
        if url.pathExtension.lowercased() == ProjectFile.fileExtension { openProject(url); return }
        guard let app = NSApp.delegate as? AppDelegate else { return }
        (app.keyController ?? app.makeWindow()).open(url: url, forceNewTab: true)
    }

    static func alert(_ title: String, _ message: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }

    // MARK: Session restore

    /// Saves which projects are open, and where, for the next launch.
    func sessionChanged() {
        guard !restoring else { return }
        let entries: [[String: Any]] = controllers.compactMap { controller in
            guard let window = controller.window else { return nil }
            var entry: [String: Any] = ["frame": NSStringFromRect(window.frame), "agentOpen": controller.agentOpen,
                                        "agentWidth": Double(controller.agentWidth)]
            if let url = controller.session.fileURL { entry["path"] = url.path } else { entry["recovery"] = controller.recoveryID.uuidString }
            if let workspace = controller.workspace { entry["workspace"] = workspace.path }
            return entry
        }
        AppState.defaults.set(entries, forKey: Self.sessionKey)
    }

    /// Reopens last launch's editor windows, and any untitled project a
    /// crash (or quit) left a recovery copy of.
    func restore() {
        restoring = true
        defer { restoring = false; sessionChanged() }
        let entries = AppState.defaults.array(forKey: Self.sessionKey) as? [[String: Any]] ?? []
        var recoveries = Dictionary(VideoRecoveryStore.loadAll().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for entry in entries {
            let frame = (entry["frame"] as? String).map(NSRectFromString)
            let workspace = (entry["workspace"] as? String).map { URL(fileURLWithPath: $0) }
            var controller: VideoEditorWindowController?
            if let path = entry["path"] as? String, FileManager.default.fileExists(atPath: path) {
                controller = openProject(URL(fileURLWithPath: path), workspace: workspace, frame: frame)
            } else if let id = (entry["recovery"] as? String).flatMap(UUID.init(uuidString:)), let recovery = recoveries.removeValue(forKey: id) {
                controller = show(EditorSession(project: recovery.project), workspace: workspace, frame: frame, recoveryID: id, recovered: true)
            }
            if let controller, entry["agentOpen"] as? Bool == true {
                controller.setAgentOpen(true, width: CGFloat(entry["agentWidth"] as? Double ?? 330))
            }
        }
        // Copies from a crash, not in the saved session.
        for recovery in recoveries.values.sorted(by: { $0.modified < $1.modified }) {
            show(EditorSession(project: recovery.project), workspace: nil, recoveryID: recovery.id, recovered: true)
        }
    }

    /// Quitting: flush autosaves and write recovery copies; never prompts.
    func prepareForQuit() {
        sessionChanged()
        for controller in controllers { controller.prepareForQuit() }
    }

    /// The window a snapshot should capture: the full-screen viewer, else the newest editor.
    var snapshotWindow: NSWindow? {
        guard let controller = controllers.last else { return nil }
        return controller.viewer.fullScreen?.window ?? controller.window
    }
}

/// Recovery copies of untitled projects, as notes keep drafts: mirrored
/// into Application Support while edited, removed once saved to a file or
/// discarded, and reopened at launch after a crash or quit.
enum VideoRecoveryStore {
    struct Entry: Codable {
        var id: UUID
        var title: String
        var modified: Date
        var project: Project
    }

    static var directory: URL {
        let directory = AppState.supportDirectory.appendingPathComponent("VideoRecovery", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func file(_ id: UUID) -> URL { directory.appendingPathComponent(id.uuidString).appendingPathExtension("json") }

    @discardableResult
    static func write(_ project: Project, id: UUID, title: String) -> Bool {
        let entry = Entry(id: id, title: title, modified: Date(), project: project)
        guard let data = try? JSONEncoder().encode(entry) else { return false }
        return (try? data.write(to: file(id), options: .atomic)) != nil
    }

    static func remove(id: UUID) {
        try? FileManager.default.removeItem(at: file(id))
    }

    static func entry(id: UUID) -> Entry? {
        (try? Data(contentsOf: file(id))).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) }
    }

    /// Every copy, oldest first; unreadable ones are skipped.
    static func loadAll() -> [Entry] {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return files.filter { $0.pathExtension == "json" }
            .compactMap { (try? Data(contentsOf: $0)).flatMap { try? JSONDecoder().decode(Entry.self, from: $0) } }
            .sorted { $0.modified < $1.modified }
    }
}
