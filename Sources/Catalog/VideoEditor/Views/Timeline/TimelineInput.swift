import AppKit

/// A gesture in progress. Until it ends, its effect is a view-only preview;
/// mouse-up commits one command (one undo step).
enum TimelineDrag {
    /// A click on a clip body that hasn't moved far enough to be a drag.
    case pending(PendingClick)
    case move(MoveDrag)
    case trim(TrimDrag)
    case fade(FadeDrag)
    case transition(TransitionDrag)
    case marquee(MarqueeDrag)
    case scrub(ScrubDrag)
}

struct PendingClick {
    var clip: String
    var start: CGPoint
    var row: TrackLayout.Row
    /// What a click without a drag does on mouse-up (deselect others).
    var collapseOnUp: Bool
}

struct MoveDrag {
    var plan: MovePlan
    var start: CGPoint
    var startRow: TrackLayout.Row
    var delta = 0
    var trackOffset = 0
    var snapper: Snapper
    var duplicate: Bool
    var insert: Bool
}

struct TrimDrag {
    var clip: String
    var edge: TrimEdge
    var ripple: Bool
    var start: CGPoint
    /// The edge's frame when the drag began.
    var original: Int
    var toFrame: Int
    var limits: ClosedRange<Int>
    var snapper: Snapper
    var group: Set<String>
}

struct FadeDrag {
    var clip: String
    var fadeIn: Bool
    var start: CGPoint
    var original: Int
    var value: Int
}

struct TransitionDrag {
    var id: String
    var edge: TransitionZone
    var start: CGPoint
    var original: Int
    var duration: Int
}

struct MarqueeDrag {
    var start: CGPoint
    var base: Set<String>
}

struct ScrubDrag {
    var started = false
    var start: CGPoint
}

extension TimelineView {
    /// Frames of pointer travel before a click on a clip becomes a drag.
    static let dragThreshold: CGFloat = 3

    // MARK: Preview

    /// What the current drag changes on screen.
    func dragPreview(_ project: Project) -> TimelineDragPreview {
        var preview = TimelineDragPreview()
        switch drag {
        case .move(let move):
            preview.moving = move.plan.group
            preview.duplicate = move.duplicate
            let delta = move.plan.clampedDelta(move.delta)
            let offset = move.plan.clampedTrackOffset(move.trackOffset, project: project)
            for address in project.trackAddresses {
                for clip in project[track: address].clips where move.plan.group.contains(clip.id) {
                    let destination = move.plan.destination(of: clip, at: address, delta: delta, trackOffset: offset)
                    var moved = clip
                    moved.start = destination.start
                    preview.placed.append((moved, destination.track))
                }
            }
        case .trim(let trim):
            let d = trim.toFrame - trim.original
            for id in trim.group {
                guard var clip = project.clip(id) else { continue }
                switch trim.edge {
                case .head:
                    if !trim.ripple { clip.start += d }
                    clip.duration -= d
                case .tail:
                    clip.duration += d
                }
                clip.duration = max(1, clip.duration)
                clip.fadeIn = min(clip.fadeIn, clip.duration)
                clip.fadeOut = min(clip.fadeOut, clip.duration - clip.fadeIn)
                preview.adjusted[id] = clip
            }
        case .fade(let fade):
            if var clip = project.clip(fade.clip) {
                if fade.fadeIn { clip.fadeIn = fade.value } else { clip.fadeOut = fade.value }
                preview.adjusted[fade.clip] = clip
            }
        case .transition(let transition):
            preview.transitionDuration[transition.id] = transition.duration
        default:
            break
        }
        return preview
    }

    // MARK: Pointer in the clip area

    private func point(_ event: NSEvent) -> CGPoint { clipArea.convert(event.locationInWindow, from: nil) }

    /// Snapping applies unless it's off, or Control is held during the drag.
    private func snaps(_ event: NSEvent) -> Bool { session.snapping != event.modifierFlags.contains(.control) }

    private var snapThresholdFrames: Double { Double(Snapper.threshold) / scale.pixelsPerFrame }

    func clipMouseDown(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        let point = point(event)
        let project = session.project
        let hit = clipArea.hit(point, timeline: self)
        let flags = event.modifierFlags
        drag = nil

        // The playhead line can be grabbed anywhere it isn't over a clip's handle.
        let playheadX = CGFloat(scale.x(ofFrame: session.playhead))
        if abs(point.x - playheadX) <= 3, session.tool == .selection {
            if case .clip(_, let zone) = hit, zone != .body {} else {
                drag = .scrub(ScrubDrag(started: false, start: point))
                return
            }
        }

        if session.tool == .blade {
            if case .clip(let id, _) = hit {
                let frame = bladeFrame(at: point.x, event: event)
                if let command = TimelineGestures.splitCommand(project: project, clip: id, at: frame) {
                    commit(command, actionName: "Blade")
                } else {
                    NSSound.beep()
                }
            }
            return
        }

        switch hit {
        case .transition(let id, let zone):
            session.selection = EditorSelection(transitions: [id])
            if zone != .body, let (_, transition) = project.transition(id), !(project.track(ofClip: transition.leftClip)?.locked ?? true) {
                drag = .transition(TransitionDrag(id: id, edge: zone, start: point, original: transition.duration, duration: transition.duration))
            }
        case .clip(let id, let zone):
            guard let address = project.address(ofClip: id) else { return }
            let locked = project[track: address.track].locked
            let clip = project[clip: address]
            switch zone {
            case .fadeIn, .fadeOut:
                guard !locked else { NSSound.beep(); return }
                drag = .fade(FadeDrag(clip: id, fadeIn: zone == .fadeIn, start: point, original: zone == .fadeIn ? clip.fadeIn : clip.fadeOut,
                                      value: zone == .fadeIn ? clip.fadeIn : clip.fadeOut))
            case .headTrim, .tailTrim:
                guard !locked else { NSSound.beep(); return }
                let edge: TrimEdge = zone == .headTrim ? .head : .tail
                let ripple = flags.contains(.option)
                guard let limits = TimelineGestures.trimLimits(project: project, clip: id, edge: edge, ripple: ripple) else { return }
                let group = Set(project.linkedClips(of: id))
                if !session.selection.clips.contains(id) { session.selection = EditorSelection(clips: group) }
                let original = edge == .head ? clip.start : clip.end
                drag = .trim(TrimDrag(clip: id, edge: edge, ripple: ripple, start: point, original: original, toFrame: original, limits: limits,
                                      snapper: Snapper(project: project, playhead: session.playhead, excluding: group), group: group))
            case .body:
                let linked = Set(project.linkedClips(of: id))
                var collapse = false
                if flags.contains(.command) {
                    if session.selection.clips.contains(id) {
                        session.selection.clips.subtract(linked)
                    } else {
                        session.selection.clips.formUnion(linked)
                        selectionAnchor = id
                    }
                    session.selection.transitions = []
                    return
                } else if flags.contains(.shift), let anchor = selectionAnchor, project.clip(anchor) != nil {
                    var range = TimelineGestures.rangeSelection(project: project, from: anchor, to: id)
                    range.formUnion(range.flatMap { project.linkedClips(of: $0) })
                    session.selection = EditorSelection(clips: range)
                } else if !session.selection.clips.contains(id) {
                    session.selection = EditorSelection(clips: linked)
                    selectionAnchor = id
                } else {
                    // Clicking inside a multi-selection keeps it for dragging; a plain click collapses it on mouse-up.
                    collapse = true
                    selectionAnchor = id
                }
                if !locked, let row = trackLayout.row(address.track) {
                    drag = .pending(PendingClick(clip: id, start: point, row: row, collapseOnUp: collapse))
                }
            }
        case .empty:
            let base = flags.contains(.command) || flags.contains(.shift) ? session.selection.clips : []
            if !flags.contains(.command), !flags.contains(.shift) { session.selection = EditorSelection() }
            drag = .marquee(MarqueeDrag(start: contentPoint(point), base: base))
        }
        markDirty(.clips)
    }

    func clipMouseDragged(_ event: NSEvent) {
        let point = point(event)
        let project = session.project
        autoscroll(at: point)
        switch drag {
        case .pending(let click):
            guard hypot(point.x - click.start.x, point.y - click.start.y) >= Self.dragThreshold,
                  let plan = MovePlan(project: project, anchor: click.clip, selection: session.selection.clips) else { return }
            let flags = event.modifierFlags
            drag = .move(MoveDrag(plan: plan, start: click.start, startRow: click.row,
                                  snapper: Snapper(project: project, playhead: session.playhead, excluding: plan.group),
                                  duplicate: flags.contains(.option), insert: flags.contains(.command) && flags.contains(.shift)))
            clipMouseDragged(event)
            return
        case .move(var move):
            let flags = event.modifierFlags
            move.duplicate = flags.contains(.option)
            move.insert = flags.contains(.command) && flags.contains(.shift)
            var delta = Int(((point.x - move.start.x) / CGFloat(scale.pixelsPerFrame)).rounded())
            delta = move.plan.clampedDelta(delta)
            snapFrame = nil
            if snaps(event), let snap = move.snapper.snap(edges: move.plan.edges.map { $0 + delta }, threshold: snapThresholdFrames) {
                delta = move.plan.clampedDelta(delta + snap.delta)
                snapFrame = snap.target.frame
            }
            move.delta = delta
            move.trackOffset = move.plan.clampedTrackOffset(trackLayout.trackOffset(from: move.startRow, toY: contentPoint(point).y), project: project)
            drag = .move(move)
        case .trim(var trim):
            var frame = trim.original + Int(((point.x - trim.start.x) / CGFloat(scale.pixelsPerFrame)).rounded())
            snapFrame = nil
            if snaps(event), let snap = trim.snapper.snap(Double(frame), threshold: snapThresholdFrames) {
                frame = snap.frame
                snapFrame = snap.frame
            }
            trim.toFrame = min(max(frame, trim.limits.lowerBound), trim.limits.upperBound)
            if snapFrame != nil, trim.toFrame != snapFrame { snapFrame = nil }
            drag = .trim(trim)
        case .fade(var fade):
            guard let clip = project.clip(fade.clip) else { return }
            let delta = Int(((point.x - fade.start.x) / CGFloat(scale.pixelsPerFrame)).rounded())
            let value = fade.original + (fade.fadeIn ? delta : -delta)
            fade.value = min(max(0, value), clip.duration - (fade.fadeIn ? clip.fadeOut : clip.fadeIn))
            drag = .fade(fade)
        case .transition(var transition):
            let delta = Int(((point.x - transition.start.x) / CGFloat(scale.pixelsPerFrame)).rounded())
            let change = transition.edge == .leftEdge ? -2 * delta : 2 * delta
            transition.duration = TimelineGestures.clampedTransitionDuration(project: project, transition: transition.id,
                                                                             requested: transition.original + change) ?? transition.original
            drag = .transition(transition)
        case .marquee(let marquee):
            let current = contentPoint(point)
            let rect = CGRect(x: min(marquee.start.x, current.x), y: min(marquee.start.y, current.y),
                              width: abs(current.x - marquee.start.x), height: abs(current.y - marquee.start.y))
            marqueeRect = rect
            let frames = scale.frameContaining(x: Double(rect.minX))..<(scale.frameContaining(x: Double(rect.maxX)) + 1)
            let tracks = Set(trackLayout.rows.filter { $0.maxY > rect.minY && $0.y < rect.maxY }.map(\.id))
            var clips = TimelineGestures.marqueeSelection(project: project, frames: frames, tracks: tracks)
            clips.formUnion(marquee.base)
            if session.selection.clips != clips { session.selection = EditorSelection(clips: clips) }
        case .scrub(var scrub):
            let frame = scale.nearestFrame(atX: Double(point.x))
            if !scrub.started {
                scrub.started = true
                session.transport?.beginScrub()
                drag = .scrub(scrub)
            }
            scrubTo(frame)
        case nil:
            break
        }
        markDirty(.clips)
    }

    func clipMouseUp(_ event: NSEvent) {
        let project = session.project
        defer {
            drag = nil
            snapFrame = nil
            marqueeRect = nil
            markDirty(.clips)
        }
        switch drag {
        case .pending(let click):
            if click.collapseOnUp { session.selection = EditorSelection(clips: Set(project.linkedClips(of: click.clip))) }
        case .move(let move):
            let mode: EditMode = move.insert ? .insert : .overwrite
            guard let command = move.plan.command(project: project, delta: move.delta, trackOffset: move.trackOffset,
                                                  mode: mode, duplicate: move.duplicate) else { return }
            let name = move.duplicate ? "Duplicate" : (move.insert ? "Insert Move" : "Move")
            drag = nil
            if let result = commit(command, actionName: name), move.duplicate {
                session.selection = EditorSelection(clips: Set(result.diff.added(.clip)))
            }
        case .trim(let trim):
            drag = nil
            if let command = TimelineGestures.trimCommand(project: project, clip: trim.clip, edge: trim.edge, toFrame: trim.toFrame, ripple: trim.ripple) {
                commit(command)
            }
        case .fade(let fade):
            drag = nil
            if let clip = project.clip(fade.clip), let command = TimelineGestures.fadeCommand(clip: clip, fadeIn: fade.fadeIn, frames: fade.value) {
                commit(command, actionName: fade.fadeIn ? "Fade In" : "Fade Out")
            }
        case .transition(let transition):
            drag = nil
            if transition.duration != transition.original {
                commit(.setTransition(id: transition.id, duration: transition.duration), actionName: "Transition Duration")
            }
        case .scrub(let scrub):
            if scrub.started {
                session.transport?.endScrub()
            } else {
                seek(to: scale.nearestFrame(atX: Double(point(event).x)))
            }
        default:
            break
        }
    }

    func clipMouseMoved(_ event: NSEvent) {
        let point = point(event)
        let hit = clipArea.hit(point, timeline: self)
        var hovered: String?
        if case .clip(let id, _) = hit { hovered = id }
        if hovered != hoveredClip {
            hoveredClip = hovered
            markDirty(.clips)
        }
        if session.tool == .blade {
            let frame: Int? = hovered != nil ? bladeFrame(at: point.x, event: event) : nil
            if frame != bladeFrame { bladeFrame = frame; markDirty(.clips) }
            NSCursor.crosshair.set()
            return
        }
        if bladeFrame != nil { bladeFrame = nil; markDirty(.clips) }
        switch hit {
        case .clip(_, .headTrim), .clip(_, .tailTrim), .transition(_, .leftEdge), .transition(_, .rightEdge):
            NSCursor.resizeLeftRight.set()
        case .clip(_, .fadeIn), .clip(_, .fadeOut):
            NSCursor.pointingHand.set()
        default:
            NSCursor.arrow.set()
        }
    }

    func clipMouseExited(_ event: NSEvent) {
        if hoveredClip != nil || bladeFrame != nil {
            hoveredClip = nil
            bladeFrame = nil
            markDirty(.clips)
        }
        NSCursor.arrow.set()
    }

    /// The frame the blade cuts at under x: snapped to the playhead and edges.
    func bladeFrame(at x: CGFloat, event: NSEvent?) -> Int {
        let frame = scale.nearestFrame(atX: Double(x))
        let snapping = event.map(snaps) ?? session.snapping
        guard snapping else { return frame }
        let snapper = Snapper(project: session.project, playhead: session.playhead)
        return snapper.snap(Double(frame), threshold: snapThresholdFrames)?.frame ?? frame
    }

    /// Scrolls while a drag nears the clip area's left or right edge.
    private func autoscroll(at point: CGPoint) {
        guard drag != nil else { return }
        let width = clipAreaSize.width, edge: CGFloat = 24
        var shift = 0.0
        if point.x < edge { shift = Double(point.x - edge) }
        if point.x > width - edge { shift = Double(point.x - (width - edge)) }
        guard shift != 0 else { return }
        scale.originFrame += shift * 0.5 / scale.pixelsPerFrame
        clampScroll()
    }

    // MARK: Ruler: click to jump, drag to scrub

    func rulerMouseDown(_ event: NSEvent) {
        window?.makeFirstResponder(self)
        drag = .scrub(ScrubDrag(started: false, start: ruler.convert(event.locationInWindow, from: nil)))
    }

    func rulerMouseDragged(_ event: NSEvent) {
        guard case .scrub(var scrub) = drag else { return }
        let x = ruler.convert(event.locationInWindow, from: nil).x
        if !scrub.started {
            scrub.started = true
            session.transport?.beginScrub()
            drag = .scrub(scrub)
        }
        autoscroll(at: CGPoint(x: x, y: 0))
        scrubTo(scale.nearestFrame(atX: Double(x)))
    }

    func rulerMouseUp(_ event: NSEvent) {
        guard case .scrub(let scrub) = drag else { return }
        drag = nil
        if scrub.started {
            session.transport?.endScrub()
        } else {
            seek(to: scale.nearestFrame(atX: Double(ruler.convert(event.locationInWindow, from: nil).x)))
        }
    }

    private func scrubTo(_ frame: Int) {
        if let transport = session.transport { transport.scrub(toFrame: frame) } else { session.playhead = frame }
    }

    func seek(to frame: Int) {
        let frame = max(0, frame)
        if let transport = session.transport { transport.seek(toFrame: frame) } else { session.playhead = frame }
    }

    // MARK: Scrolling and zooming

    override func scrollWheel(with event: NSEvent) {
        let flags = event.modifierFlags
        let location = clipArea.convert(event.locationInWindow, from: nil)
        let anchorX = Double(min(max(location.x, 0), clipAreaSize.width))
        // ⌘-scroll and Option-scroll zoom around the pointer.
        if flags.contains(.command) || flags.contains(.option) {
            let delta = event.hasPreciseScrollingDeltas ? Double(event.scrollingDeltaY + event.scrollingDeltaX) : Double(event.scrollingDeltaY) * 8
            guard delta != 0 else { return }
            zoom(by: exp(delta * 0.01), aroundX: anchorX)
            return
        }
        var dx = Double(event.scrollingDeltaX), dy = Double(event.scrollingDeltaY)
        if !event.hasPreciseScrollingDeltas {
            dx *= 10
            dy *= 10
        }
        // Lock a trackpad pan to its first clear direction, as scroll views do.
        if event.phase == .began || (event.phase == [] && event.momentumPhase == []) { scrollAxis = nil }
        if event.phase == .began || event.phase == .changed {
            if scrollAxis == nil, abs(dx) + abs(dy) > 0.5 {
                scrollAxis = abs(dx) > abs(dy) * 2 ? .horizontal : (abs(dy) > abs(dx) * 2 ? .vertical : .free)
            }
        }
        switch scrollAxis {
        case .horizontal: dy = 0
        case .vertical: dx = 0
        default: break
        }
        if dx != 0 {
            scale.originFrame -= dx / scale.pixelsPerFrame
        }
        if dy != 0 {
            if maxScrollY > 0 {
                scrollY -= CGFloat(dy)
            } else if !event.hasPreciseScrollingDeltas, dx == 0 {
                // A mouse wheel with nothing to scroll vertically scrolls time.
                scale.originFrame -= dy / scale.pixelsPerFrame
            }
        }
        clampScroll()
    }

    override func magnify(with event: NSEvent) {
        let location = clipArea.convert(event.locationInWindow, from: nil)
        zoom(by: 1 + Double(event.magnification), aroundX: Double(min(max(location.x, 0), clipAreaSize.width)))
    }

    override func smartMagnify(with event: NSEvent) { zoomToFit() }

    enum ScrollAxis { case horizontal, vertical, free }

    // MARK: Track heights

    /// Sets a track's height; video tracks grow upward, so their bottom (and
    /// what's under it) stays put on screen.
    func setTrackHeight(_ height: CGFloat, for id: String, keepingBottom: Bool) {
        let old = trackLayout.row(id: id)?.height ?? height
        trackHeights[id] = height
        rebuildLayout()
        if keepingBottom { scrollY += height - old }
        clampScroll()
        markDirty(.all)
    }

    // MARK: Keys

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        let fps = Int(fps.framesPerSecond.rounded())
        switch event.keyCode {
        case 123: // ←
            step(flags.contains(.shift) ? -fps : -1); return
        case 124: // →
            step(flags.contains(.shift) ? fps : 1); return
        case 126: // ↑ previous cut
            if let cut = TimelineGestures.adjacentCut(project: session.project, from: session.playhead, forward: false) { seek(to: cut); reveal(frame: cut) }
            return
        case 125: // ↓ next cut
            if let cut = TimelineGestures.adjacentCut(project: session.project, from: session.playhead, forward: true) { seek(to: cut); reveal(frame: cut) }
            return
        case 115: // Home
            seek(to: 0); reveal(frame: 0); return
        case 119: // End
            seek(to: session.project.duration); reveal(frame: session.project.duration); return
        case 51, 117: // ⌫ and ⌦
            if flags.contains(.shift) { rippleDelete(nil) } else { delete(nil) }
            return
        case 53: // Esc
            session.selection = EditorSelection(); return
        default:
            break
        }
        guard flags.isEmpty || flags == .shift else { super.keyDown(with: event); return }
        switch (key, flags.contains(.shift)) {
        case (" ", false): session.transport?.togglePlay()
        case ("j", false): session.transport?.shuttle(direction: -1)
        case ("k", false): session.transport?.pause()
        case ("l", false): session.transport?.shuttle(direction: 1)
        case ("a", false): session.tool = .selection
        case ("b", false): session.tool = .blade
        case ("n", false): session.snapping.toggle()
        case ("z", true): zoomToFit()
        default: super.keyDown(with: event)
        }
    }

    private func step(_ frames: Int) {
        if let transport = session.transport {
            transport.step(frames: frames)
        } else {
            session.playhead = max(0, session.playhead + frames)
        }
        reveal(frame: session.playhead)
    }

    /// ⌘-keys the timeline handles itself when it has focus and no menu took them.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self else { return super.performKeyEquivalent(with: event) }
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard flags.contains(.command) else { return super.performKeyEquivalent(with: event) }
        let shift = flags.contains(.shift)
        let action: Selector? = switch (key, shift) {
        case ("b", false): #selector(splitAtPlayhead(_:))
        case ("t", false): #selector(addTransition(_:))
        case ("l", false): #selector(toggleLink(_:))
        case ("d", false): #selector(duplicate(_:))
        case ("a", false): #selector(selectAll(_:))
        case ("c", false): #selector(copy(_:))
        case ("x", false): #selector(cut(_:))
        case ("v", false): #selector(paste(_:))
        case ("z", false): #selector(undo(_:))
        case ("z", true): #selector(redo(_:))
        case ("=", _), ("+", _): #selector(zoomTimelineIn(_:))
        case ("-", _): #selector(zoomTimelineOut(_:))
        default: nil
        }
        guard let action else { return super.performKeyEquivalent(with: event) }
        if validate(action) { NSApp.sendAction(action, to: self, from: self) } else { NSSound.beep() }
        return true
    }
}

