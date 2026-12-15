import AppKit

/// The timeline's responder-chain actions, their validation, context menus and drops.
extension TimelineView: NSMenuItemValidation, NSUserInterfaceValidations {

    // MARK: Edit actions

    @objc func cut(_ sender: Any?) {
        guard !session.selection.clips.isEmpty else { return }
        pendingDirectEdits += 1
        do {
            if try session.cutSelection() == nil { pendingDirectEdits -= 1 }
        } catch {
            pendingDirectEdits -= 1
            NSSound.beep()
        }
        rebuildLayout()
    }

    @objc func copy(_ sender: Any?) {
        if !session.copySelection() { NSSound.beep() }
    }

    @objc func paste(_ sender: Any?) {
        pendingDirectEdits += 1
        do {
            if try session.paste() == nil { pendingDirectEdits -= 1; NSSound.beep() }
        } catch {
            pendingDirectEdits -= 1
            NSSound.beep()
        }
        rebuildLayout()
        reveal(frame: session.playhead)
    }

    @objc func delete(_ sender: Any?) {
        if !session.selection.clips.isEmpty {
            commit(.deleteClips(ids: Array(session.selection.clips).sorted()))
        } else if let transition = session.selection.transitions.first {
            commit(.removeTransition(id: transition))
        }
    }

    @objc func rippleDelete(_ sender: Any?) {
        guard !session.selection.clips.isEmpty else { return }
        commit(.deleteClips(ids: Array(session.selection.clips).sorted(), ripple: true))
    }

    @objc func duplicate(_ sender: Any?) {
        guard !session.selection.clips.isEmpty else { return }
        if let result = commit(.duplicateClips(ids: Array(session.selection.clips).sorted())) {
            session.selection = EditorSelection(clips: Set(result.diff.added(.clip)))
        }
    }

    @objc override func selectAll(_ sender: Any?) {
        let project = session.project
        session.selection = EditorSelection(clips: Set(project.trackAddresses.flatMap { project[track: $0].clips.map(\.id) }))
    }

    /// ⌘B: splits the selected clips at the playhead, or every clip under it.
    @objc func splitAtPlayhead(_ sender: Any?) {
        let frame = session.playhead
        let project = session.project
        let selected = session.selection.clips.filter { id in project.clip(id).map { $0.start < frame && frame < $0.end } ?? false }
        commit(.splitClips(atFrame: frame, ids: selected.isEmpty ? nil : selected.sorted()), actionName: "Split")
    }

    /// ⌘T: the default transition at the selected cuts, or the one nearest the playhead.
    @objc func addTransition(_ sender: Any?) {
        let kind = (sender as? NSMenuItem)?.representedObject as? String
        let project = session.project
        let cuts = TimelineGestures.transitionCuts(project: project, selection: session.selection.clips, playhead: session.playhead,
                                                   targetVideoTrack: session.targetVideoTrack)
        guard let command = TimelineGestures.addTransitionCommand(project: project, cuts: cuts, kind: kind.flatMap(TransitionKind.init(rawValue:))) else {
            NSSound.beep()
            return
        }
        if let result = commit(command) {
            session.selection = EditorSelection(transitions: Set(result.diff.added(.transition)))
        }
    }

    @objc func toggleLink(_ sender: Any?) {
        guard let command = TimelineGestures.linkCommand(project: session.project, selection: session.selection.clips) else { NSSound.beep(); return }
        commit(command)
    }

    @objc func toggleClipEnabled(_ sender: Any?) {
        guard let command = TimelineGestures.toggleEnabledCommand(project: session.project, selection: session.selection.clips) else { return }
        let enabling = session.selection.clips.compactMap { session.project.clip($0) }.allSatisfy { !$0.enabled }
        commit(command, actionName: enabling ? "Enable Clip" : "Disable Clip")
    }

    @objc func toggleSnapping(_ sender: Any?) { session.snapping.toggle() }

    /// Tag 0 (or represented object "selection") picks Selection; 1 ("blade") the Blade.
    @objc func selectTool(_ sender: Any?) {
        var blade = false
        if let item = sender as? NSMenuItem, let name = item.representedObject as? String { blade = name == "blade" }
        else if let control = sender as? NSValidatedUserInterfaceItem { blade = control.tag == 1 }
        if let segmented = sender as? NSSegmentedControl { blade = segmented.selectedSegment == 1 }
        session.tool = blade ? .blade : .selection
        bladeFrame = nil
        markDirty([.clips])
        corner.needsDisplay = true
    }

    @objc func zoomTimelineIn(_ sender: Any?) { zoomAroundPlayhead(by: TimelineZoom.stepFactor) }
    @objc func zoomTimelineOut(_ sender: Any?) { zoomAroundPlayhead(by: 1 / TimelineZoom.stepFactor) }
    @objc func zoomTimelineToFit(_ sender: Any?) { zoomToFit() }

    /// Zooms and scrolls to show a frame range (the assistant's
    /// `editor_playback` reveal): `sender` is an `NSDictionary` of `from` and `to` frames.
    @objc func revealTimelineRange(_ sender: Any?) {
        guard let range = sender as? NSDictionary, let from = (range["from"] as? NSNumber)?.intValue,
              let to = (range["to"] as? NSNumber)?.intValue else { return }
        scale = TimelineZoom.reveal(from: from, to: to, projectFrames: session.project.duration, fps: fps, width: Double(clipAreaSize.width))
    }

    @objc func undo(_ sender: Any?) { session.undo() }
    @objc func redo(_ sender: Any?) { session.redo() }

    // MARK: Context-menu actions

    @objc func splitClipHere(_ sender: NSMenuItem) {
        guard let (id, frame) = sender.representedObject as? (String, Int),
              let command = TimelineGestures.splitCommand(project: session.project, clip: id, at: frame) else { NSSound.beep(); return }
        commit(command, actionName: "Split")
    }

    @objc func addTransitionAtCut(_ sender: NSMenuItem) {
        guard let (cut, kind) = sender.representedObject as? (TimelineGestures.Cut, TransitionKind),
              let command = TimelineGestures.addTransitionCommand(project: session.project, cuts: [cut], kind: kind) else { NSSound.beep(); return }
        commit(command)
    }

    @objc func setTransitionKind(_ sender: NSMenuItem) {
        guard let (id, kind) = sender.representedObject as? (String, TransitionKind) else { return }
        guard let (_, transition) = session.project.transition(id),
              let handles = session.project.cutHandles(left: transition.leftClip, right: transition.rightClip) else { return }
        let duration = min(transition.duration, max(1, handles.maxDuration(kind)))
        commit(.setTransition(id: id, kind: kind, duration: duration))
    }

    @objc func removeTransitionItem(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        commit(.removeTransition(id: id))
    }

    @objc func addVideoTrack(_ sender: Any?) { commit(.addTrack(kind: .video)) }
    @objc func addAudioTrack(_ sender: Any?) { commit(.addTrack(kind: .audio)) }

    @objc func deleteTrack(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        commit(.removeTrack(id: id), actionName: "Delete Track")
    }

    @objc func toggleTrackLock(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String, let track = session.project.track(id) else { return }
        commit(.setTrack(id: id, properties: TrackProperties(locked: !track.locked)), actionName: track.locked ? "Unlock Track" : "Lock Track")
    }

    // MARK: Validation

    func validate(_ action: Selector) -> Bool {
        let selection = session.selection
        let project = session.project
        switch action {
        case #selector(cut(_:)), #selector(copy(_:)), #selector(duplicate(_:)), #selector(rippleDelete(_:)), #selector(toggleClipEnabled(_:)):
            return !selection.clips.isEmpty && !session.isReadOnly
        case #selector(delete(_:)):
            return !selection.isEmpty && !session.isReadOnly
        case #selector(paste(_:)):
            return NSPasteboard.general.data(forType: EditorSession.clipboardType) != nil && !session.isReadOnly
        case #selector(selectAll(_:)):
            return project.duration > 0
        case #selector(splitAtPlayhead(_:)):
            return !project.clips(at: session.playhead).filter { project[clip: $0].start < session.playhead }.isEmpty && !session.isReadOnly
        case #selector(addTransition(_:)):
            return !TimelineGestures.transitionCuts(project: project, selection: selection.clips, playhead: session.playhead,
                                                    targetVideoTrack: session.targetVideoTrack).isEmpty
        case #selector(toggleLink(_:)):
            return TimelineGestures.linkCommand(project: project, selection: selection.clips) != nil
        case #selector(undo(_:)): return session.canUndo
        case #selector(redo(_:)): return session.canRedo
        case #selector(zoomTimelineIn(_:)): return scale.pixelsPerFrame < TimelineZoom.maxPixelsPerFrame - 1e-9
        case #selector(zoomTimelineOut(_:)):
            return scale.pixelsPerFrame > TimelineZoom.limits(projectFrames: project.duration, fps: fps, width: clipAreaSize.width).lowerBound + 1e-9
        default:
            return responds(to: action)
        }
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        return validate(action)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        guard let action = item.action else { return false }
        switch action {
        case #selector(toggleSnapping(_:)):
            item.state = session.snapping ? .on : .off
        case #selector(selectTool(_:)):
            let blade = (item.representedObject as? String) == "blade" || item.tag == 1
            item.state = (session.tool == .blade) == blade ? .on : .off
        case #selector(toggleLink(_:)):
            let linked = session.selection.clips.contains { session.project.clip($0)?.linkID != nil }
            item.title = linked ? "Unlink Clips" : "Link Clips"
        case #selector(toggleClipEnabled(_:)):
            let enabling = !session.selection.clips.isEmpty && session.selection.clips.compactMap { session.project.clip($0) }.allSatisfy { !$0.enabled }
            item.title = enabling ? "Enable Clip" : "Disable Clip"
        case #selector(undo(_:)):
            item.title = session.undoActionName.map { "Undo \($0)" } ?? "Undo"
        case #selector(redo(_:)):
            item.title = session.redoActionName.map { "Redo \($0)" } ?? "Redo"
        default:
            break
        }
        return validate(action)
    }

    // MARK: Context menus

    func clipMenu(for event: NSEvent) -> NSMenu? {
        let point = clipArea.convert(event.locationInWindow, from: nil)
        let project = session.project
        let menu = NSMenu()
        menu.autoenablesItems = true
        @discardableResult func item(_ title: String, _ action: Selector, _ object: Any? = nil) -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = object
            menu.addItem(item)
            return item
        }
        switch clipArea.hit(point, timeline: self) {
        case .clip(let id, _):
            if !session.selection.clips.contains(id) { session.selection = EditorSelection(clips: Set(project.linkedClips(of: id))) }
            let frame = scale.nearestFrame(atX: Double(point.x))
            item("Split Here", #selector(splitClipHere(_:)), (id, frame))
            item("Split at Playhead", #selector(splitAtPlayhead(_:)))
            menu.addItem(.separator())
            item("Delete", #selector(delete(_:)))
            item("Ripple Delete", #selector(rippleDelete(_:)))
            item("Duplicate", #selector(duplicate(_:)))
            menu.addItem(.separator())
            item("Disable Clip", #selector(toggleClipEnabled(_:)))
            item("Link Clips", #selector(toggleLink(_:)))
            // Answered by the editor window (nil target), absent from bare harness windows.
            menu.addItem(withTitle: "Reveal in Finder", action: #selector(VideoEditorWindowController.revealClipsInFinder(_:)), keyEquivalent: "")
            if let track = project.track(ofClip: id) {
                let cuts = TimelineGestures.cuts(on: track).filter { ($0.left == id || $0.right == id) && track.transition(left: $0.left, right: $0.right) == nil }
                if !cuts.isEmpty {
                    menu.addItem(.separator())
                    for cut in cuts {
                        let side = cut.right == id ? "Head" : "Tail"
                        item("Add Cross Dissolve at \(side)", #selector(addTransitionAtCut(_:)), (cut, TransitionKind.crossDissolve))
                        item("Add Dip to Black at \(side)", #selector(addTransitionAtCut(_:)), (cut, TransitionKind.dipToBlack))
                    }
                }
                for transition in track.transitions(of: id) {
                    item(transition.rightClip == id ? "Remove Transition at Head" : "Remove Transition at Tail", #selector(removeTransitionItem(_:)), transition.id)
                }
            }
        case .transition(let id, _):
            session.selection = EditorSelection(transitions: [id])
            guard let (_, transition) = project.transition(id) else { return nil }
            item("Cross Dissolve", #selector(setTransitionKind(_:)), (id, TransitionKind.crossDissolve)).state = transition.kind == .crossDissolve ? .on : .off
            item("Dip to Black", #selector(setTransitionKind(_:)), (id, TransitionKind.dipToBlack)).state = transition.kind == .dipToBlack ? .on : .off
            menu.addItem(.separator())
            item("Remove Transition", #selector(removeTransitionItem(_:)), id)
        case .empty(let zone):
            item("Paste", #selector(paste(_:)))
            item("Select All", #selector(selectAll(_:)))
            menu.addItem(.separator())
            item("Add Video Track", #selector(addVideoTrack(_:)))
            item("Add Audio Track", #selector(addAudioTrack(_:)))
            if case .track(let row) = zone {
                item("Delete Track \(row.kind == .video ? "V" : "A")\(row.index + 1)", #selector(deleteTrack(_:)), row.id)
            }
        }
        return menu
    }

    func headerMenu(for event: NSEvent, part: TimelineHeaderView.Part?) -> NSMenu? {
        let menu = NSMenu()
        func item(_ title: String, _ action: Selector, _ object: Any? = nil) {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
            item.target = self
            item.representedObject = object
            menu.addItem(item)
        }
        item("Add Video Track", #selector(addVideoTrack(_:)))
        item("Add Audio Track", #selector(addAudioTrack(_:)))
        var row: TrackLayout.Row?
        switch part {
        case .row(let r), .target(let r), .lock(let r), .visibility(let r), .resize(let r): row = r
        default: break
        }
        if let row, let track = session.project.track(row.id) {
            menu.addItem(.separator())
            item(track.locked ? "Unlock Track" : "Lock Track", #selector(toggleTrackLock(_:)), row.id)
            item("Delete Track", #selector(deleteTrack(_:)), row.id)
        }
        return menu
    }

    // MARK: Drops (media from the pool, files from Finder)

    /// What a drop carries: pool media (the pool's format,
    /// `EditorPasteboard.items(for:)`: ids on the first item, a file URL on
    /// each), else media files from Finder or Catalog's sidebar.
    func droppedMedia(from pasteboard: NSPasteboard) -> (ids: [String], urls: [URL]) {
        if let ids = EditorPasteboard.mediaIDs(from: pasteboard) {
            return (ids.filter { session.project.media($0) != nil }, [])
        }
        return ([], EditorPasteboard.mediaFileURLs(from: pasteboard))
    }

    /// Where a drop at `info`'s location lands: the track (nil for a new
    /// one of `newKind`), the frame, and whether it inserts.
    private func dropTarget(_ info: NSDraggingInfo) -> (track: TrackLayout.Row?, newKind: TrackKind?, frame: Int, insert: Bool) {
        let point = clipArea.convert(info.draggingLocation, from: nil)
        var frame = scale.nearestFrame(atX: Double(point.x))
        if session.snapping, let snap = Snapper(project: session.project, playhead: session.playhead).snap(Double(frame), threshold: Double(Snapper.threshold) / scale.pixelsPerFrame) {
            frame = snap.frame
            snapFrame = snap.frame
        } else {
            snapFrame = nil
        }
        let insert = NSEvent.modifierFlags.contains(.command)
        switch trackLayout.zone(atY: point.y + scrollY) {
        case .track(let row): return (row, nil, frame, insert)
        case .newVideoTrack: return (nil, .video, frame, insert)
        case .newAudioTrack: return (nil, .audio, frame, insert)
        case .divider: return (trackLayout.videoRows.last, nil, frame, insert)
        }
    }

    func dragUpdated(_ info: NSDraggingInfo) -> NSDragOperation {
        let (ids, urls) = droppedMedia(from: info.draggingPasteboard)
        guard !ids.isEmpty || !urls.isEmpty, !session.isReadOnly else { return [] }
        let target = dropTarget(info)
        let project = session.project
        let fps = project.settings.fps
        var ghosts: [TimelineGhost] = []
        var at = target.frame
        let kind = target.track?.kind ?? target.newKind ?? .video
        let y: CGFloat, height: CGFloat
        if let row = target.track {
            y = row.y + 1; height = row.height - 2
        } else if kind == .video {
            y = 2; height = TrackLayout.addRowHeight - 4
        } else {
            y = trackLayout.height - TrackLayout.addRowHeight + 2; height = TrackLayout.addRowHeight - 4
        }
        let items: [(String, Int, Bool, Bool)] = ids.isEmpty
            ? urls.map { ($0.lastPathComponent, fps.nearestFrame(toSeconds: 5), true, kind == .video) }
            : ids.compactMap { id in project.media(id).map { ($0.name, TimelineGestures.defaultDuration(of: $0, fps: fps),
                                                               TimelineGestures.accepts(kind, media: $0), $0.hasAudio && kind == .video) } }
        for (name, duration, valid, linkedAudio) in items {
            let x0 = CGFloat(scale.x(ofFrame: at)), x1 = CGFloat(scale.x(ofFrame: at + duration))
            ghosts.append(TimelineGhost(rect: CGRect(x: x0, y: y, width: x1 - x0, height: height), kind: kind, name: name, valid: valid))
            if linkedAudio, target.track != nil, let row = trackLayout.audioRows.first(where: { $0.index == min(target.track!.index, max(0, project.audioTracks.count - 1)) }) {
                ghosts.append(TimelineGhost(rect: CGRect(x: x0, y: row.y + 1, width: x1 - x0, height: row.height - 2), kind: .audio, name: name, valid: valid))
            }
            at += duration
        }
        dropGhosts = ghosts
        markDirty(.clips)
        return ghosts.contains { $0.valid } ? .copy : []
    }

    func dragExited() {
        dropGhosts = []
        snapFrame = nil
        markDirty(.clips)
    }

    func performDrop(_ info: NSDraggingInfo) -> Bool {
        let (ids, urls) = droppedMedia(from: info.draggingPasteboard)
        let target = dropTarget(info)
        dragExited()
        if !ids.isEmpty {
            return place(media: ids, target: target)
        }
        guard !urls.isEmpty else { return false }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.session.beginUndoGroup("Import and Insert")
            defer { self.session.endUndoGroup() }
            do {
                self.pendingDirectEdits += 1
                let result = try await self.session.importMedia(urls)
                if result.diff.isEmpty { self.pendingDirectEdits -= 1 }
                let added = result.diff.added(.media)
                let existing = urls.compactMap { url in self.session.project.media.first { $0.path == url.standardizedFileURL.path }?.id }
                _ = self.place(media: added.isEmpty ? existing : added, target: target)
            } catch {
                self.pendingDirectEdits -= 1
                self.session.notice = error.localizedDescription
                NSSound.beep()
            }
        }
        return true
    }

    /// Inserts media at a drop target, making a track first if it's above or below the others.
    @discardableResult
    func place(media ids: [String], target: (track: TrackLayout.Row?, newKind: TrackKind?, frame: Int, insert: Bool)) -> Bool {
        var trackID = target.track?.id
        session.beginUndoGroup("Insert")
        defer { session.endUndoGroup() }
        let depth = session.undoStack.count
        if trackID == nil, let kind = target.newKind {
            guard let result = commit(.addTrack(kind: kind)) else { return false }
            trackID = result.diff.added(.track).first
        }
        guard let trackID,
              let command = TimelineGestures.dropCommand(project: session.project, media: ids, track: trackID, at: target.frame, insert: target.insert) else {
            if session.undoStack.count > depth { session.undo() }
            NSSound.beep()
            return false
        }
        guard let result = commit(command) else {
            if session.undoStack.count > depth { session.undo() }
            return false
        }
        session.selection = EditorSelection(clips: Set(result.diff.added(.clip)))
        return true
    }
}
