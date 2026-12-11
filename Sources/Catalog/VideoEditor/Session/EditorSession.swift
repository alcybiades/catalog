import AppKit
import Observation

/// What the timeline has selected.
struct EditorSelection: Equatable, Sendable {
    var clips: Set<String> = []
    var transitions: Set<String> = []
    var isEmpty: Bool { clips.isEmpty && transitions.isEmpty }
}

/// The timeline's pointer tools.
enum EditTool: String, Sendable {
    /// Select, move and trim (A).
    case selection
    /// Cut clips where clicked (B).
    case blade
}

/// One change to the open project, for views that animate edits.
struct ProjectChange: Sendable {
    enum Reason: Equatable, Sendable {
        case edit
        case undo
        case redo
        /// The file changed on disk (an agent, another machine).
        case outside
    }
    let old: Project
    let new: Project
    let diff: ProjectDiff
    let reason: Reason
    /// The undo name of the step ("Ripple Delete", "Assistant Edit").
    let actionName: String
    /// One of a gesture's edits (an undo group is open: a slider, a viewer
    /// drag): views follow it at once instead of animating.
    var gesture = false
}

/// The editor's one mutable hub: the project, its file, undo, selection,
/// playhead, and the view state the views share. Headless, so tests drive
/// it as the window does.
///
/// Every change goes through `apply`, which runs the pure reducer and keeps
/// the previous project for undo. Outside changes to the file arrive as one
/// undoable step. With a file, changes autosave after a short pause.
@MainActor @Observable
final class EditorSession {
    /// The undo name for edits that arrive through the file.
    static let outsideEditName = "Assistant Edit"
    /// Undo keeps this many steps.
    static let undoLimit = 500

    private(set) var project: Project
    private(set) var fileURL: URL?
    /// A file from a newer Catalog opens read-only: edits are refused and nothing is saved.
    private(set) var isReadOnly = false
    /// Something for the window to tell the user: a read-only file, an
    /// outside change that couldn't be used, a failed save.
    var notice: String?

    var selection = EditorSelection()
    /// The frame under the playhead.
    var playhead = 0
    /// Playback, set by the editor window; nil in headless sessions (tests, tools without a window).
    @ObservationIgnored weak var transport: EditorTransport?
    var snapping = true
    var tool = EditTool.selection
    /// Where paste and insert put clips; nil means V1 / A1.
    var targetVideoTrack: String?
    var targetAudioTrack: String?

    /// Media opened for composition, by id. Media still loading is absent;
    /// media that couldn't be opened is in `offlineMedia`.
    private(set) var loadedMedia: [String: LoadedMedia] = [:]
    private(set) var offlineMedia: [String: String] = [:]
    /// Changes whenever loaded media does, so views reading `composition` refresh.
    private(set) var mediaGeneration = 0

    /// The latest change, for views that observe rather than iterate `changes()`.
    private(set) var lastChange: ProjectChange?

    private(set) var undoStack: [Step] = []
    private(set) var redoStack: [Step] = []
    struct Step: Sendable {
        let project: Project
        let actionName: String
    }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var undoActionName: String? { undoStack.last?.actionName }
    var redoActionName: String? { redoStack.last?.actionName }

    /// The project differs from its file (before autosave catches up).
    private(set) var hasUnsavedChanges = false

    @ObservationIgnored let library: MediaLibrary
    /// How long editing must pause before an autosave.
    @ObservationIgnored var autosaveDelay: Duration = .seconds(1)
    @ObservationIgnored private var unknownFields = UnknownFields()
    /// The bytes last read from or written to the file: tells our own writes
    /// from someone else's.
    @ObservationIgnored private var diskData: Data?
    @ObservationIgnored private var watcher: FileWatcher?
    @ObservationIgnored private var autosave: Task<Void, Never>?
    /// Media id → the path being loaded, loaded, or found offline: a relink changes the path and reloads.
    @ObservationIgnored private var loading: [String: String] = [:]
    @ObservationIgnored private var loadedPaths: [String: String] = [:]
    @ObservationIgnored private var offlinePaths: [String: String] = [:]
    @ObservationIgnored private var loadTasks: [Task<Void, Never>] = []
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var cachedComposition: (revision: Int, generation: Int, built: BuiltComposition)?
    @ObservationIgnored private var subscribers: [UUID: AsyncStream<ProjectChange>.Continuation] = [:]
    /// The open undo group: its name, and whether its step is on the stack yet.
    @ObservationIgnored private var undoGroup: (actionName: String, opened: Bool)?
    @ObservationIgnored private var undoGroupNesting = 0

    init(project: Project = Project(), fileURL: URL? = nil, library: MediaLibrary = .shared) {
        self.project = project
        self.fileURL = fileURL
        self.library = library
        loadMissingMedia()
    }

    /// Opens a `.cve` file and starts following it.
    static func open(_ url: URL, library: MediaLibrary = .shared) throws -> EditorSession {
        let data = try Data(contentsOf: url)
        let contents = try ProjectFile.decode(data, fileURL: url)
        let session = EditorSession(project: contents.project, fileURL: url, library: library)
        session.unknownFields = contents.unknownFields
        session.diskData = data
        session.setReadOnly(contents.newerVersion)
        session.watch()
        return session
    }

    /// A new project made for one piece of media: its size and frame rate,
    /// with the media on V1 and its sound linked on A1.
    static func untitled(with mediaURL: URL, library: MediaLibrary = .shared) async throws -> EditorSession {
        let media = try await MediaLibrary.probe(mediaURL)
        var settings = Settings()
        if media.size.width > 0, media.size.height > 0 {
            settings.width = max(16, media.size.width / 2 * 2)
            settings.height = max(16, media.size.height / 2 * 2)
        }
        if media.fps > 0 { settings.fps = .nearestStandard(to: media.fps) }
        var project = Project(settings: settings)
        let track = media.hasVideo ? project.videoTracks[0].id : project.audioTracks[0].id
        project = try project.applying(.batch(commands: [
            .importMedia(media: [media]),
            .insertClip(mediaID: media.id, track: track, at: 0),
        ])).project
        return EditorSession(project: project, library: library)
    }

    // MARK: Editing

    /// Applies a command as one undo step named `actionName` (default: the
    /// command's own name). Throws `EditError` and changes nothing if the
    /// command is refused.
    @discardableResult
    func apply(_ command: EditCommand, actionName: String? = nil) throws -> EditResult {
        guard !isReadOnly else { throw EditError("this project is from a newer version of Catalog and is open read-only") }
        let result = try project.applying(command)
        if !result.diff.isEmpty {
            commit(result.project, diff: result.diff, reason: .edit, actionName: actionName ?? command.actionName)
        }
        return result
    }

    /// Replaces the whole project (Revert to Saved) as one undo step. The
    /// project is validated as a file would be; nothing changes if it's invalid.
    func revert(to saved: Project, actionName: String = "Revert") throws {
        guard !isReadOnly else { throw EditError("this project is from a newer version of Catalog and is open read-only") }
        try ProjectFile.validate(saved)
        guard saved != project else { return }
        commit(saved, diff: ProjectDiff(from: project, to: saved), reason: .edit, actionName: actionName)
    }

    func undo() {
        guard !isReadOnly, let step = undoStack.popLast() else { return }
        redoStack.append(Step(project: project, actionName: step.actionName))
        replace(with: step.project, reason: .undo, actionName: step.actionName)
    }

    func redo() {
        guard !isReadOnly, let step = redoStack.popLast() else { return }
        undoStack.append(Step(project: project, actionName: step.actionName))
        replace(with: step.project, reason: .redo, actionName: step.actionName)
    }

    // MARK: Gestures

    var isGroupingUndo: Bool { undoGroup != nil }

    /// Starts a gesture (a drag in the viewer, a slider or scrubbed field in
    /// the inspector, a multi-step insert from the timeline): every edit until
    /// `endUndoGroup` applies at once, for live preview, but together they
    /// make one undo step named `actionName`. A group begun inside another
    /// joins it; a gesture that changes nothing leaves no step.
    func beginUndoGroup(_ actionName: String) {
        undoGroupNesting += 1
        if undoGroupNesting == 1 { undoGroup = (actionName, false) }
    }

    func endUndoGroup() {
        undoGroupNesting = max(0, undoGroupNesting - 1)
        if undoGroupNesting == 0 { undoGroup = nil }
    }

    /// A new state the user can undo: the old one goes on the undo stack
    /// (once per undo group).
    private func commit(_ new: Project, diff: ProjectDiff, reason: ProjectChange.Reason, actionName: String) {
        if reason == .edit, let group = undoGroup {
            if !group.opened {
                undoStack.append(Step(project: project, actionName: group.actionName))
                if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
                undoGroup = (group.actionName, true)
            }
            redoStack.removeAll()
            replace(with: new, diff: diff, reason: reason, actionName: group.actionName)
            return
        }
        undoStack.append(Step(project: project, actionName: actionName))
        if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
        redoStack.removeAll()
        replace(with: new, diff: diff, reason: reason, actionName: actionName)
    }

    private func replace(with new: Project, diff: ProjectDiff? = nil, reason: ProjectChange.Reason, actionName: String) {
        let old = project
        project = new
        revision += 1
        let change = ProjectChange(old: old, new: new, diff: diff ?? ProjectDiff(from: old, to: new), reason: reason, actionName: actionName,
                                   gesture: reason == .edit && undoGroup != nil)
        pruneSelection()
        lastChange = change
        for continuation in subscribers.values { continuation.yield(change) }
        loadMissingMedia()
        if reason == .outside {
            hasUnsavedChanges = false
        } else {
            hasUnsavedChanges = fileURL != nil
            scheduleAutosave()
        }
    }

    private func pruneSelection() {
        selection.clips = selection.clips.filter { project.clip($0) != nil }
        selection.transitions = selection.transitions.filter { project.transition($0) != nil }
        if let id = targetVideoTrack, project.address(ofTrack: id) == nil { targetVideoTrack = nil }
        if let id = targetAudioTrack, project.address(ofTrack: id) == nil { targetAudioTrack = nil }
    }

    /// Every change from now on, until the caller stops iterating.
    func changes() -> AsyncStream<ProjectChange> {
        let (stream, continuation) = AsyncStream.makeStream(of: ProjectChange.self, bufferingPolicy: .bufferingNewest(64))
        let id = UUID()
        subscribers[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.subscribers[id] = nil }
        }
        return stream
    }

    // MARK: Media

    /// Probes files and adds them to the pool as one undo step; returns
    /// the result (its `created` ids are the new media).
    @discardableResult
    func importMedia(_ urls: [URL]) async throws -> EditResult {
        var refs: [MediaRef] = []
        for url in urls { refs.append(try await MediaLibrary.probe(url)) }
        return try apply(.importMedia(media: refs))
    }

    /// Starts opening any media not yet loaded (or whose file was relinked).
    private func loadMissingMedia() {
        for media in project.media {
            let path = media.path
            guard loading[media.id] != path, loadedPaths[media.id] != path, offlinePaths[media.id] != path else { continue }
            loading[media.id] = path
            let library = library
            loadTasks.append(Task { [weak self] in
                let result: Result<LoadedMedia, Error>
                do { result = .success(try await library.load(media)) } catch { result = .failure(error) }
                self?.finishLoading(media, result)
            })
        }
    }

    private func finishLoading(_ media: MediaRef, _ result: Result<LoadedMedia, Error>) {
        guard loading[media.id] == media.path else { return }
        loading[media.id] = nil
        switch result {
        case .success(let loaded):
            loadedMedia[media.id] = loaded
            loadedPaths[media.id] = media.path
            offlineMedia[media.id] = nil
            offlinePaths[media.id] = nil
        case .failure(let error):
            loadedMedia[media.id] = nil
            loadedPaths[media.id] = nil
            offlineMedia[media.id] = error.localizedDescription
            offlinePaths[media.id] = media.path
        }
        mediaGeneration += 1
    }

    /// Waits until every media item has loaded or failed to.
    func waitForMedia() async {
        while !loadTasks.isEmpty {
            let tasks = loadTasks
            loadTasks.removeAll()
            for task in tasks { await task.value }
        }
    }

    /// The project built for playback, rebuilt only after an edit or once
    /// more media has loaded. Media still loading counts as offline.
    var composition: BuiltComposition {
        _ = mediaGeneration
        _ = project
        if let cached = cachedComposition, cached.revision == revision, cached.generation == mediaGeneration { return cached.built }
        let usable = loadedMedia.filter { loadedPaths[$0.key] == project.media($0.key)?.path }
        let built = CompositionBuilder.build(project, media: usable)
        cachedComposition = (revision, mediaGeneration, built)
        return built
    }

    // MARK: File

    /// Saves to the session's file now.
    func save() throws {
        guard let fileURL else { throw CocoaError(.fileNoSuchFile) }
        try write(to: fileURL)
    }

    /// Saves to a new file, which the session then follows and autosaves.
    func save(to url: URL) throws {
        guard !isReadOnly else { throw EditError("this project is from a newer version of Catalog and is open read-only") }
        watcher = nil
        fileURL = url
        try write(to: url)
        watch()
    }

    /// Writes any pending autosave and stops following the file.
    func close() {
        if autosave != nil, hasUnsavedChanges { try? save() }
        autosave?.cancel()
        autosave = nil
        watcher = nil
        for continuation in subscribers.values { continuation.finish() }
        subscribers.removeAll()
        for task in loadTasks { task.cancel() }
    }

    private func write(to url: URL) throws {
        autosave?.cancel()
        autosave = nil
        let data = try ProjectFile.encode(project, fileURL: url, unknownFields: unknownFields)
        if data != diskData || !FileManager.default.fileExists(atPath: url.path) {
            do { try data.write(to: url, options: .atomic) } catch {
                notice = "Couldn't save \(url.lastPathComponent): \(error.localizedDescription)"
                throw error
            }
            diskData = data
        }
        hasUnsavedChanges = false
    }

    private func scheduleAutosave() {
        guard fileURL != nil, !isReadOnly else { return }
        autosave?.cancel()
        let delay = autosaveDelay
        autosave = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            self.autosave = nil
            try? self.save()
        }
    }

    private func watch() {
        guard let fileURL else { return }
        watcher = FileWatcher(url: fileURL) { [weak self] in self?.fileChanged() }
    }

    private func setReadOnly(_ newerVersion: Int?) {
        isReadOnly = newerVersion != nil
        if let newerVersion {
            notice = "This project was saved by a newer version of Catalog (file version \(newerVersion)); it is open read-only."
        }
    }

    /// The file changed on disk. Someone else's valid change becomes one
    /// undoable step; an invalid one is reported and ignored.
    func fileChanged() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL), data != diskData else { return }
        let contents: ProjectFile.Contents
        do { contents = try ProjectFile.decode(data, fileURL: fileURL) } catch {
            notice = "\(fileURL.lastPathComponent) changed on disk but can't be used: \(error.localizedDescription)"
            return
        }
        diskData = data
        unknownFields = contents.unknownFields
        setReadOnly(contents.newerVersion)
        guard contents.project != project else { return }
        autosave?.cancel()
        autosave = nil
        commit(contents.project, diff: ProjectDiff(from: project, to: contents.project), reason: .outside, actionName: Self.outsideEditName)
    }

    // MARK: Clipboard

    /// What goes on the pasteboard: the clips and the media they use, so a
    /// paste into another project can bring the media along.
    struct ClipboardContents: Codable, Sendable {
        var clips: [CopiedClip]
        var media: [MediaRef]
    }

    static let clipboardType = NSPasteboard.PasteboardType("com.grant.catalog.video-clips")

    /// The selected clips (with their linked clips) as clipboard contents,
    /// positioned relative to the earliest and the lowest track of each kind.
    func copiedSelection() -> ClipboardContents? {
        let ids = Set(selection.clips.flatMap { project.linkedClips(of: $0) })
        let addresses = project.trackAddresses.flatMap { address in
            project[track: address].clips.indices.map { ClipAddress(track: address, index: $0) }
        }.filter { ids.contains(project[clip: $0].id) }
        guard let first = addresses.map({ project[clip: $0].start }).min() else { return nil }
        let lowest = Dictionary(grouping: addresses, by: \.track.kind).mapValues { $0.map(\.track.index).min()! }
        let clips = addresses.map { address -> CopiedClip in
            var clip = project[clip: address]
            clip.start -= first
            return CopiedClip(clip: clip, kind: address.track.kind, trackOffset: address.track.index - lowest[address.track.kind]!)
        }
        let mediaIDs = Set(clips.map(\.clip.mediaID))
        return ClipboardContents(clips: clips, media: project.media.filter { mediaIDs.contains($0.id) })
    }

    /// Puts the selection on the pasteboard; false if nothing is selected.
    @discardableResult
    func copySelection(to pasteboard: NSPasteboard = .general) -> Bool {
        guard let contents = copiedSelection(), let data = try? JSONEncoder().encode(contents) else { return false }
        pasteboard.clearContents()
        return pasteboard.setData(data, forType: Self.clipboardType)
    }

    /// Copies the selection, then deletes it (without closing the gap).
    @discardableResult
    func cutSelection(to pasteboard: NSPasteboard = .general) throws -> EditResult? {
        guard copySelection(to: pasteboard) else { return nil }
        return try apply(.deleteClips(ids: Array(selection.clips)), actionName: "Cut")
    }

    /// Pastes clips at the playhead on the targeted tracks, overwriting,
    /// importing any media they need. Selects the pasted clips and moves the
    /// playhead to their end. Nil if the pasteboard holds no clips.
    @discardableResult
    func paste(from pasteboard: NSPasteboard = .general) throws -> EditResult? {
        guard let data = pasteboard.data(forType: Self.clipboardType),
              var contents = try? JSONDecoder().decode(ClipboardContents.self, from: data), !contents.clips.isEmpty else { return nil }
        // Reuse pool items for the same files; import the rest.
        var imports: [MediaRef] = []
        for media in contents.media {
            if let existing = project.media.first(where: { $0.path == media.path }) {
                for index in contents.clips.indices where contents.clips[index].clip.mediaID == media.id {
                    contents.clips[index].clip.mediaID = existing.id
                }
            } else if project.media(media.id) == nil {
                imports.append(media)
            }
        }
        let paste = EditCommand.pasteClips(clips: contents.clips, at: playhead, videoTrack: targetVideoTrack, audioTrack: targetAudioTrack)
        let result = try apply(imports.isEmpty ? paste : .batch(commands: [.importMedia(media: imports), paste]), actionName: "Paste")
        selection = EditorSelection(clips: Set(result.diff.added(.clip)))
        playhead += contents.clips.map(\.clip.end).max() ?? 0
        return result
    }
}
