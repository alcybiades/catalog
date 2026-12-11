import AppKit

/// The timeline and inspector inside the editor window: one command
/// implementation wherever the focus is, shared keys, the pool's drag
/// payload, gesture undo groups and the ripple preview.
@MainActor
func runIntegrationTests(_ fixtures: [String: Fixture], library: MediaLibrary) async {
    print("— Integration")
    do {
        let red = try await ref(fixtures["red"]!)
        var project = testProject(media: [red, tenSeconds])
        edit(&project, .insertClip(mediaID: "red", track: "V1", at: 0, withLinkedAudio: false))
        edit(&project, .insertClip(mediaID: "red", track: "V1", at: 90, withLinkedAudio: false))
        let session = EditorSession(project: project, library: library)
        let controller = VideoEditorWindows.shared.show(session, workspace: nil)
        defer { controller.window?.close() }
        guard let window = controller.window else { check("integration: a window", false); return }
        let first = session.project.track("V1")!.clips[0].id, second = session.project.track("V1")!.clips[1].id

        // The window hosts the real timeline and inspector.
        check("integration: the timeline sits in the window's lower area", controller.timeline.isDescendant(of: window.contentView!))
        check("integration: the inspector sits beside the viewer",
              controller.inspector.superview === controller.viewer.superview?.superview && controller.inspector.isDescendant(of: window.contentView!))

        // One implementation: with the viewer (or pool) focused, the
        // timeline's actions still reach the timeline.
        window.makeFirstResponder(controller.viewer)
        for action in [#selector(TimelineView.splitAtPlayhead(_:)), #selector(TimelineView.delete(_:)), #selector(TimelineView.rippleDelete(_:)),
                       #selector(TimelineView.toggleLink(_:)), #selector(TimelineView.selectAll(_:)), #selector(TimelineView.zoomTimelineIn(_:)),
                       #selector(TimelineView.toggleSnapping(_:)), #selector(TimelineView.selectTool(_:))] {
            check("routing: \(action) goes to the timeline from the viewer",
                  (window.supplementalTarget(forAction: action, sender: nil) as AnyObject?) === controller.timeline)
        }
        check("routing: the window controller no longer has its own split", !controller.responds(to: Selector(("splitClips:"))))
        check("routing: document actions stay with the window", (window.supplementalTarget(forAction: #selector(VideoEditorWindowController.exportVideo(_:)), sender: nil) as AnyObject?) !== controller.timeline)

        // Keys: tools and snapping are the session's.
        try? await Task.sleep(for: .milliseconds(500))
        func key(_ characters: String, code: UInt16, shift: Bool = false) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? [.shift] : [], timestamp: 0, windowNumber: window.windowNumber,
                             context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
        }
        let snapping = session.snapping
        _ = EditorKeys.handle(key("b", code: 11), session: session, fullScreen: nil, from: nil)
        check("keys: B picks the blade", session.tool == .blade)
        _ = EditorKeys.handle(key("a", code: 0), session: session, fullScreen: nil, from: nil)
        check("keys: A picks selection", session.tool == .selection)
        _ = EditorKeys.handle(key("n", code: 45), session: session, fullScreen: nil, from: nil)
        check("keys: N toggles snapping", session.snapping == !snapping)
        session.snapping = snapping
        check("keys: the transport's keys go to the engine", EditorKeys.handle(key(String(UnicodeScalar(UInt8(0x1D))), code: 124), session: session, fullScreen: nil, from: nil)
              && session.playhead == 1)
        check("keys: ⌘B is the editor's split", EditorKeys.shortcuts.contains { $0.key == "b" && $0.action == #selector(TimelineView.splitAtPlayhead(_:)) })

        // The assistant's reveal: the range fills the view, padded.
        let shown = TimelineZoom.reveal(from: 300, to: 600, projectFrames: 9000, fps: .fps30, width: 1000)
        let visible = shown.visibleFrames(width: 1000)
        check("reveal: the range shows with padding on both sides", visible.lowerBound < 300 && visible.lowerBound >= 280
              && visible.upperBound > 600 && visible.upperBound <= 625, "\(visible)")
        let tiny = TimelineZoom.reveal(from: 100, to: 101, projectFrames: 9000, fps: .fps30, width: 1000)
        check("reveal: a frame or two stops at frame zoom, centred", tiny.pixelsPerFrame == TimelineZoom.maxPixelsPerFrame
              && tiny.visibleFrames(width: 1000).contains(100))
        let whole = TimelineZoom.reveal(from: 0, to: 9000, projectFrames: 9000, fps: .fps30, width: 1000)
        check("reveal: the whole project stops at the fit zoom",
              abs(whole.pixelsPerFrame - TimelineZoom.limits(projectFrames: 9000, fps: .fps30, width: 1000).lowerBound) < 1e-12 && whole.originFrame == 0)
        controller.timeline.perform(NSSelectorFromString("revealTimelineRange:"), with: ["from": 30, "to": 60] as NSDictionary)
        check("reveal: the timeline takes the tools' call", controller.timeline.scale.x(ofFrame: 30) >= 0
              && controller.timeline.scale.x(ofFrame: 60) <= Double(controller.timeline.clipAreaSize.width)
              && controller.timeline.scale.pixelsPerFrame > 10)

        // The toolbar's zoom buttons follow the timeline.
        controller.timeline.zoomToFit()
        check("zoom: at fit the timeline can't zoom out", !controller.timeline.validate(#selector(TimelineView.zoomTimelineOut(_:))))

        // The pool's drag payload is what the timeline's drop reads.
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("catalog-integration-\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        EditorPasteboard.write([red, tenSeconds], to: pasteboard)
        let dropped = controller.timeline.droppedMedia(from: pasteboard)
        check("drop: pool media arrive as ids", dropped.ids == ["red", "m10"] && dropped.urls.isEmpty)
        let row = controller.timeline.trackLayout.videoRows.first { $0.id == "V2" }
        let before = session.undoStack.count
        check("drop: placing pool media inserts clips", controller.timeline.place(media: ["red"], target: (row, nil, 30, false))
              && session.project.track("V2")?.clips.count == 1 && session.undoStack.count == before + 1)
        session.undo()

        // A gesture (slider, viewer drag) is one undo step, and its changes say so.
        final class Box { var gestures: [Bool] = [] }
        let box = Box()
        let stream = session.changes()
        let listener = Task { @MainActor in for await change in stream { box.gestures.append(change.gesture) } }
        let depth = session.undoStack.count
        session.beginUndoGroup("Opacity")
        session.beginUndoGroup("Nested")
        for value in [0.9, 0.7, 0.5] { try session.apply(.setClip(id: first, properties: ClipProperties(opacity: value))) }
        session.endUndoGroup()
        session.endUndoGroup()
        check("undo group: a slider drag (with a nested group) is one step, named by the outer one",
              session.undoStack.count == depth + 1 && session.undoActionName == "Opacity")
        try session.apply(.setClip(id: first, properties: ClipProperties(opacity: 0.4)))
        try? await Task.sleep(for: .milliseconds(50))
        listener.cancel()
        session.undo()
        check("undo group: undoing after it steps back to the drag's end", session.project.clip(first)?.opacity == 0.5)
        session.undo()
        check("undo group: and then to before the drag", session.project.clip(first)?.opacity == 1)
        check("undo group: its changes are marked as a gesture", box.gestures == [true, true, true, false], "\(box.gestures)")

        // A ripple trim previews later clips moving, live.
        let timeline = controller.timeline
        timeline.stageTrim(clip: first, edge: .tail, deltaFrames: -30, ripple: true)
        let preview = timeline.dragPreview(session.project)
        check("ripple preview: the trimmed clip shortens", preview.adjusted[first]?.duration == 60)
        check("ripple preview: the next clip moves up with it", preview.adjusted[second]?.start == 60 && preview.shifted.contains { $0.0.id == second })
        timeline.drag = nil
        timeline.ripplePreview = nil
        timeline.stageTrim(clip: first, edge: .tail, deltaFrames: -30)
        check("trim preview: a plain trim leaves the next clip", timeline.dragPreview(session.project).adjusted[second] == nil)
        timeline.drag = nil
    } catch {
        check("integration: \(error)", false)
    }
}
