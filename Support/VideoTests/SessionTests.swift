import AppKit

@MainActor
func runSessionTests(_ fixtures: [String: Fixture], library: MediaLibrary, directory: URL) async {
    print("— Session")
    let folder = directory.appendingPathComponent("Sessions", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let pasteboard = NSPasteboard(name: NSPasteboard.Name("catalog-video-tests-\(UUID().uuidString)"))
    defer { pasteboard.releaseGlobally() }
    do {
        // Undo and redo.
        let red = try await ref(fixtures["red"]!), green = try await ref(fixtures["green"]!)
        let session = EditorSession(project: testProject(media: [red, green]), library: library)
        var changes: [ProjectChange] = []
        let stream = session.changes()
        let listener = Task { for await change in stream { changes.append(change) } }
        let inserted = try session.apply(.insertClip(mediaID: "red", track: "V1", at: 0))
        let clip = inserted.created[0]
        session.selection.clips = [clip]
        try session.apply(.trimClip(id: clip, edge: .tail, toFrame: 60, ripple: true))
        check("edits stack up for undo with their names", session.undoStack.count == 2 && session.undoActionName == "Ripple Trim" && !session.canRedo)
        session.undo()
        check("undo restores the previous project", session.project.clip(clip)?.duration == 90 && session.redoActionName == "Ripple Trim")
        session.undo()
        check("undo back to the start empties the timeline and the selection", session.project.duration == 0 && session.selection.isEmpty && !session.canUndo)
        session.redo()
        session.redo()
        check("redo replays both edits", session.project.clip(clip)?.duration == 60 && !session.canRedo)
        session.undo()
        try session.apply(.setClip(id: clip, properties: ClipProperties(opacity: 0.5)), actionName: "Opacity")
        check("a new edit clears redo and takes its given name", !session.canRedo && session.undoActionName == "Opacity")
        do {
            try session.apply(.trimClip(id: "missing", edge: .head, toFrame: 0))
            check("a refused edit throws", false)
        } catch {
            check("a refused edit changes nothing", error is EditError && session.undoStack.count == 2)
        }
        await waitUntil("change stream") { changes.count == 8 }
        check("the change stream carries diffs and reasons", changes.first?.reason == .edit && changes.first?.diff.added(.clip).count == 2
              && changes[2].reason == .undo && changes[4].reason == .redo)
        check("the last change is observable too", session.lastChange?.actionName == "Opacity")
        listener.cancel()

        // The composition is built from loaded media and cached.
        await session.waitForMedia()
        check("media loads for composition", session.loadedMedia.count == 2 && session.offlineMedia.isEmpty)
        let built = session.composition
        check("the session builds its project's composition", built.segments[clip] != nil && built.project == session.project)
        check("the composition is cached until something changes", session.composition.composition === built.composition)
        try session.apply(.moveClips(ids: [clip], deltaFrames: 10))
        check("an edit rebuilds it", session.composition.segments[clip]?.clipRange.start == FrameRate.fps30.time(ofFrame: 10))
        try session.apply(.importMedia(media: [MediaRef(id: "gone", path: "/nonexistent/gone.mov", kind: .video, duration: 4)]))
        await session.waitForMedia()
        check("missing media is reported offline", session.offlineMedia["gone"] != nil && session.loadedMedia["gone"] == nil)

        // Clipboard.
        session.selection.clips = [clip]
        session.playhead = 200
        check("copy puts the selection on a private pasteboard", session.copySelection(to: pasteboard) && pasteboard.data(forType: EditorSession.clipboardType) != nil)
        let pasted = try session.paste(from: pasteboard)
        let pastedClips = pasted?.created.compactMap { session.project.clip($0) } ?? []
        check("paste places the clips and their audio at the playhead", pastedClips.count == 2 && pastedClips.allSatisfy { $0.start == 200 && $0.duration == 90 })
        check("paste selects the pasted clips and moves past them", session.selection.clips == Set(pasted!.created) && session.playhead == 290)
        let other = EditorSession(project: testProject(), library: library)
        other.targetVideoTrack = "V2"
        other.targetAudioTrack = "A2"
        try other.paste(from: pasteboard)
        check("paste into another project brings the media along", other.project.media.map(\.path) == [red.path]
              && layout(other.project, "V2") == "[0,90)" && layout(other.project, "A2") == "[0,90)" && other.undoStack.count == 1)
        other.selection.clips = Set(other.project.track("V2")!.clips.map(\.id))
        try other.cutSelection(to: pasteboard)
        check("cut removes the clips and their linked audio", other.project.duration == 0 && other.undoActionName == "Cut")
        other.close()

        // Saving, autosave, and following the file.
        let file = folder.appendingPathComponent("Edit.cve")
        session.autosaveDelay = .milliseconds(100)
        try session.save(to: file)
        check("save writes the project", (try? ProjectFile.read(file).project) == session.project && !session.hasUnsavedChanges)
        try session.apply(.setClip(id: clip, properties: ClipProperties(opacity: 0.25)))
        check("an edit marks the project unsaved", session.hasUnsavedChanges)
        await waitUntil("autosave") { (try? ProjectFile.read(file).project.clip(clip)?.opacity) == 0.25 }
        check("autosave writes after a pause", !session.hasUnsavedChanges)

        let before = session.project
        var outside = before
        edit(&outside, .splitClips(atFrame: 40))
        try ProjectFile.write(outside, to: file)
        await waitUntil("outside change") { session.project == outside }
        check("an outside change to the file arrives as one undo step", session.undoActionName == EditorSession.outsideEditName
              && session.lastChange?.reason == .outside && session.lastChange?.diff.added(.clip).count == 2)
        session.undo()
        check("an outside change can be undone", session.project == before)
        await waitUntil("autosave after undo") { (try? ProjectFile.read(file).project) == before }
        try Data("{ broken".utf8).write(to: file)
        await waitUntil("bad outside change") { session.notice != nil }
        check("an unusable outside change is reported and ignored", session.notice?.contains("can't be used") == true && session.project == before)
        session.close()

        // Opening files.
        try ProjectFile.write(outside, to: file)
        let reopened = try EditorSession.open(file, library: library)
        check("open reads the project and starts clean", reopened.project == outside && !reopened.canUndo && !reopened.isReadOnly)
        reopened.close()
        let newer = folder.appendingPathComponent("Newer.cve")
        try Data(#"{"version": 99, "settings": {"fps": 25}}"#.utf8).write(to: newer)
        let readOnly = try EditorSession.open(newer, library: library)
        do {
            try readOnly.apply(.addTrack(kind: .video))
            check("a newer file opens read-only", false)
        } catch {
            check("a newer file opens read-only", readOnly.isReadOnly && readOnly.notice?.contains("newer version") == true && error is EditError)
        }
        readOnly.close()

        // A project made for one piece of media.
        let untitled = try await EditorSession.untitled(with: fixtures["portrait"]!.url, library: library)
        let settings = untitled.project.settings
        check("an untitled project takes the media's size and rate", settings.width == 360 && settings.height == 640 && settings.fps == .fps30)
        check("an untitled project holds the media on V1", layout(untitled.project, untitled.project.videoTracks[0].id) == "[0,60)" && !untitled.canUndo)
        let withSound = try await EditorSession.untitled(with: fixtures["red"]!.url, library: library)
        let v = withSound.project.videoTracks[0].clips, a = withSound.project.audioTracks[0].clips
        check("its sound is linked on A1", v.count == 1 && a.count == 1 && v[0].linkID == a[0].linkID && v[0].linkID != nil)
        let soundOnly = try await EditorSession.untitled(with: fixtures["tone"]!.url, library: library)
        check("sound alone goes on A1", soundOnly.project.audioTracks[0].clips.count == 1 && soundOnly.project.videoTracks[0].clips.isEmpty)

        // Importing probes and adds media as one step.
        let importing = EditorSession(library: library)
        let result = try await importing.importMedia([fixtures["blue"]!.url, fixtures["still"]!.url])
        check("import probes files into the pool", importing.project.media.map(\.kind) == [.video, .image] && result.created.count == 2
              && importing.undoActionName == "Import Media")
        for session in [untitled, withSound, soundOnly, importing] { session.close() }
    } catch {
        check("session", false, "\(error)")
    }
}
