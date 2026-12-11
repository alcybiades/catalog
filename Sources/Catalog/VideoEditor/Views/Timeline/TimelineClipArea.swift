import AppKit
import QuartzCore

/// The clip area: track rows, clip and transition layers, and the overlay
/// (playhead, snap line, blade, marquee, drop ghosts). Layer-hosting: it
/// owns its layer tree and keeps a layer only for each visible clip,
/// recycling the rest from a pool.
final class TimelineClipArea: NSView {
    weak var timeline: TimelineView?

    private let root = CALayer()
    private let rowsLayer = CALayer()
    private let clipsLayer = CALayer()
    private let transitionsLayer = CALayer()
    private let overlay = CALayer()
    private var rowLayers: [CALayer] = []
    private let dividerLayer = CALayer()
    private let playheadLayer = CALayer()
    private let snapLayer = CALayer()
    private let bladeLayer = CALayer()
    private let marqueeLayer = CALayer()
    private var ghostLayers: [CALayer] = []

    private(set) var activeClips: [String: TimelineClipLayer] = [:]
    private var clipPool: [TimelineClipLayer] = []
    private var activeTransitions: [String: TimelineTransitionLayer] = [:]
    private var transitionPool: [TimelineTransitionLayer] = []
    /// Where each visible clip is drawn (view coordinates), for hit-testing and accessibility.
    private(set) var clipRects: [String: CGRect] = [:]
    private(set) var transitionRects: [String: CGRect] = [:]

    /// How far beyond the visible width clip layers extend.
    static let margin = 160.0
    /// Clip layers sit in "anchor" coordinates: x from `anchorFrame` at
    /// `anchorPPF`, y in content space. Scrolling moves only the containers'
    /// bounds; the anchor moves when the zoom changes or it drifts far.
    private var anchorFrame = 0.0
    private var anchorPPF = 0.0
    private(set) var offset = CGPoint.zero
    private var mediaSource: [MediaRef] = []
    private var mediaByID: [String: (MediaRef, String)] = [:]

    override init(frame: NSRect) {
        super.init(frame: frame)
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        for sub in [rowsLayer, clipsLayer, transitionsLayer, overlay] { root.addSublayer(sub) }
        rowsLayer.addSublayer(dividerLayer)
        for sub in [snapLayer, bladeLayer, marqueeLayer, playheadLayer] { overlay.addSublayer(sub) }
        marqueeLayer.borderWidth = 1
        snapLayer.isHidden = true
        bladeLayer.isHidden = true
        marqueeLayer.isHidden = true
        setAccessibilityRole(.group)
        setAccessibilityLabel("Timeline clips")
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func layout() {
        super.layout()
        for sub in [rowsLayer, clipsLayer, transitionsLayer, overlay] { sub.frame = bounds }
    }

    func applyColors(_ colors: TimelineColors) {
        root.backgroundColor = colors.background.cgColor
        playheadLayer.backgroundColor = colors.playhead.cgColor
        snapLayer.backgroundColor = colors.snap.cgColor
        bladeLayer.backgroundColor = colors.playhead.withAlphaComponent(0.9).cgColor
        marqueeLayer.borderColor = colors.marquee.cgColor
        marqueeLayer.backgroundColor = colors.marquee.withAlphaComponent(0.14).cgColor
        dividerLayer.backgroundColor = colors.header.blended(withFraction: 0.25, of: .black)!.cgColor
    }

    /// Drops every clip layer (after a theme or scale change) so they redraw.
    func resetLayers() {
        for layer in activeClips.values { layer.removeFromSuperlayer() }
        for layer in clipPool { layer.removeFromSuperlayer() }
        for layer in activeTransitions.values { layer.removeFromSuperlayer() }
        for layer in transitionPool { layer.removeFromSuperlayer() }
        activeClips.removeAll()
        clipPool.removeAll()
        activeTransitions.removeAll()
        transitionPool.removeAll()
    }

    // MARK: Rows

    func layoutRows(_ timeline: TimelineView) {
        let layout = timeline.trackLayout, width = bounds.width, scrollY = timeline.scrollY
        let colors = timeline.colors
        let project = timeline.session.project
        while rowLayers.count < layout.rows.count {
            let layer = CALayer()
            let line = CALayer()
            line.name = "hairline"
            layer.addSublayer(line)
            rowsLayer.addSublayer(layer)
            rowLayers.append(layer)
        }
        for (index, layer) in rowLayers.enumerated() {
            guard index < layout.rows.count else { layer.isHidden = true; continue }
            let row = layout.rows[index]
            layer.isHidden = false
            layer.frame = CGRect(x: 0, y: row.y, width: width, height: row.height)
            let locked = project.tracks(row.kind).indices.contains(row.index) && project[track: row.address].locked
            layer.backgroundColor = (locked ? colors.rowLocked : (index % 2 == 0 ? colors.rowEven : colors.rowOdd)).cgColor
            let line = layer.sublayers?.first
            line?.frame = CGRect(x: 0, y: row.kind == .video ? 0 : row.height - 1, width: width, height: 1)
            line?.backgroundColor = colors.hairline.cgColor
        }
        dividerLayer.frame = CGRect(x: 0, y: layout.dividerY, width: width, height: TrackLayout.dividerHeight)
        rowsLayer.bounds.origin = CGPoint(x: 0, y: scrollY)
    }

    // MARK: Clips

    /// Lays out the visible clips and transitions, with any drag preview.
    func render(_ timeline: TimelineView, animation: ChangeAnimation?) {
        layoutRows(timeline)
        let project = timeline.session.project
        let scale = timeline.scale, layout = timeline.trackLayout
        let width = Double(bounds.width), height = bounds.height, scrollY = timeline.scrollY
        let colors = timeline.colors
        let selection = timeline.session.selection
        let offline = timeline.session.offlineMedia
        let margin = Self.margin
        let frames = TimelineScale(pixelsPerFrame: scale.pixelsPerFrame, originFrame: scale.originFrame - margin / scale.pixelsPerFrame)
            .visibleFrames(width: width + 2 * margin)
        let ppf = scale.pixelsPerFrame
        if anchorPPF != ppf || abs((scale.originFrame - anchorFrame) * ppf) > 20_000 {
            anchorFrame = scale.originFrame
            anchorPPF = ppf
        }
        let anchored = TimelineScale(pixelsPerFrame: ppf, originFrame: anchorFrame)
        let offsetX = (scale.originFrame - anchorFrame) * ppf
        offset = CGPoint(x: offsetX, y: scrollY)
        clipsLayer.bounds.origin = offset
        transitionsLayer.bounds.origin = offset
        let tool = timeline.session.tool, hovered = timeline.hoveredClip
        let generations = timeline.imageGenerations
        let rows = layout.rows(in: scrollY..<(scrollY + height))
        let preview = timeline.dragPreview(project)
        var seen = Set<String>()
        var rects: [String: CGRect] = [:]
        if mediaSource != project.media {
            mediaSource = project.media
            mediaByID = Dictionary(project.media.map { ($0.id, ($0, $0.name)) }, uniquingKeysWith: { a, _ in a })
        }
        let mediaByID = self.mediaByID
        let animating = animation != nil

        func place(_ clip: Clip, key: String, row: TrackLayout.Row, kind: TrackKind, locked: Bool, ghost: Bool) {
            let x0 = anchored.x(ofFrame: clip.start), x1 = anchored.x(ofFrame: clip.end)
            let left = max(x0, offsetX - margin), right = min(x1, offsetX + width + margin)
            guard right > left else { return }
            let rect = CGRect(x: left, y: Double(row.y) + 1, width: max(1, right - left), height: Double(row.height) - 2)
            var layer = activeClips[key]
            let isNew = layer == nil
            if layer == nil {
                layer = clipPool.popLast() ?? {
                    let made = TimelineClipLayer()
                    clipsLayer.addSublayer(made)
                    return made
                }()
                layer!.prepareForReuse()
                layer!.clipID = key
                layer!.isHidden = false
                activeClips[key] = layer
            }
            let clipLayer = layer!
            let still = isNew || !animating
            if still {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
            }
            defer { if still { CATransaction.commit() } }
            if clipLayer.frame != rect { clipLayer.frame = rect }
            if isNew, let animation, animation.added.contains(clip.id) {
                let fade = CABasicAnimation(keyPath: "opacity")
                fade.fromValue = 0
                fade.toValue = 1
                fade.duration = ChangeAnimation.duration
                clipLayer.add(fade, forKey: "fadeIn")
            }
            let entry = mediaByID[clip.mediaID]
            let media = entry?.0
            let appearance = ClipAppearance(
                clip: clip, kind: kind, name: entry?.1 ?? "Missing media", media: media,
                offline: media == nil || offline[clip.mediaID] != nil, selected: selection.clips.contains(clip.id) && !ghost,
                showsHandles: (selection.clips.contains(clip.id) || hovered == clip.id) && tool == .selection,
                locked: locked, pixelsPerFrame: scale.pixelsPerFrame, fps: project.settings.fps,
                width: x1 - x0, visible: (left - x0)..<(right - x0), screenLeft: max(0, min(offsetX - x0, x1 - x0 - 60)).rounded(),
                height: row.height - 2, ghost: ghost)
            clipLayer.configure(appearance, left: left - x0, colors: colors, cache: timeline.mediaCache, text: timeline.textImages,
                                imageGeneration: generations[clip.mediaID] ?? 0, linkImage: timeline.linkImage,
                                stripes: timeline.offlineStripes)
            seen.insert(key)
            if !ghost { rects[clip.id] = rect.offsetBy(dx: -offsetX, dy: -Double(scrollY)) }
        }

        for row in rows {
            guard project.tracks(row.kind).indices.contains(row.index) else { continue }
            let track = project[track: row.address]
            for index in TimelineCulling.visibleRange(of: track.clips, in: frames) {
                var clip = track.clips[index]
                if preview.moving.contains(clip.id), !preview.duplicate { continue }
                if let adjusted = preview.adjusted[clip.id] { clip = adjusted }
                place(clip, key: clip.id, row: row, kind: row.kind, locked: track.locked, ghost: false)
            }
        }
        // Clips a ripple brings into view.
        for (clip, address) in preview.shifted where !seen.contains(clip.id) {
            guard let row = layout.row(address), row.maxY > scrollY, row.y < scrollY + height else { continue }
            place(clip, key: clip.id, row: row, kind: address.kind, locked: project[track: address].locked, ghost: false)
        }
        // Clips being dragged, at their preview places (copies when Option-dragging).
        for (clip, address) in preview.placed {
            guard let row = layout.row(address), row.maxY > scrollY, row.y < scrollY + height else { continue }
            let key = preview.duplicate ? "copy:" + clip.id : clip.id
            place(clip, key: key, row: row, kind: address.kind, locked: false, ghost: preview.duplicate)
        }

        // Recycle what's no longer shown; fade out what an outside edit removed.
        for (key, layer) in activeClips where !seen.contains(key) {
            activeClips[key] = nil
            if let animation, animation.removed.contains(key) {
                fadeOutAndRecycle(layer)
            } else {
                layer.isHidden = true
                layer.prepareForReuse()
                clipPool.append(layer)
            }
        }
        clipRects = rects
        renderTransitions(timeline, project: project, rows: rows, preview: preview, animation: animation)
        renderOverlay(timeline)
    }

    private func fadeOutAndRecycle(_ layer: TimelineClipLayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(false)
        CATransaction.setAnimationDuration(ChangeAnimation.duration)
        CATransaction.setCompletionBlock { [weak self, weak layer] in
            guard let self, let layer else { return }
            layer.isHidden = true
            layer.prepareForReuse()
            self.clipPool.append(layer)
        }
        layer.opacity = 0
        CATransaction.commit()
    }

    private func renderTransitions(_ timeline: TimelineView, project: Project, rows: [TrackLayout.Row], preview: TimelineDragPreview,
                                   animation: ChangeAnimation?) {
        let scale = TimelineScale(pixelsPerFrame: anchorPPF, originFrame: anchorFrame), offsetX = Double(offset.x), width = Double(bounds.width)
        var seen = Set<String>()
        var rects: [String: CGRect] = [:]
        for row in rows {
            guard project.tracks(row.kind).indices.contains(row.index) else { continue }
            let track = project[track: row.address]
            for transition in track.transitions {
                if preview.moving.contains(transition.leftClip) || preview.moving.contains(transition.rightClip), !preview.duplicate { continue }
                guard let right = project.clip(transition.rightClip) else { continue }
                let duration = preview.transitionDuration[transition.id] ?? transition.duration
                var shown = transition
                shown.duration = duration
                let cut = preview.adjusted[right.id]?.start ?? right.start
                let range = shown.range(cut: cut)
                let rect = TimelineHitTesting.transitionRect(range: range, scale: scale, top: row.y + 1, height: row.height - 2)
                guard Double(rect.maxX) > offsetX - 40, Double(rect.minX) < offsetX + width + 40 else { continue }
                var layer = activeTransitions[transition.id]
                let isNew = layer == nil
                if layer == nil {
                    layer = transitionPool.popLast() ?? {
                        let made = TimelineTransitionLayer()
                        transitionsLayer.addSublayer(made)
                        return made
                    }()
                    layer!.prepareForReuse()
                    layer!.transitionID = transition.id
                    layer!.isHidden = false
                    activeTransitions[transition.id] = layer
                }
                if isNew || animation == nil {
                    CATransaction.begin()
                    CATransaction.setDisableActions(true)
                    layer!.frame = rect
                    CATransaction.commit()
                } else {
                    layer!.frame = rect
                }
                if isNew, let animation, animation.added.contains(transition.id) {
                    let fade = CABasicAnimation(keyPath: "opacity")
                    fade.fromValue = 0
                    fade.toValue = 1
                    fade.duration = ChangeAnimation.duration
                    layer!.add(fade, forKey: "fadeIn")
                }
                layer!.configure(kind: transition.kind, duration: duration, selected: timeline.session.selection.transitions.contains(transition.id),
                                 colors: timeline.colors, text: timeline.textImages)
                seen.insert(transition.id)
                rects[transition.id] = rect.offsetBy(dx: -offset.x, dy: -offset.y)
            }
        }
        for (id, layer) in activeTransitions where !seen.contains(id) {
            activeTransitions[id] = nil
            layer.isHidden = true
            layer.prepareForReuse()
            transitionPool.append(layer)
        }
        transitionRects = rects
    }

    // MARK: Overlay

    func renderOverlay(_ timeline: TimelineView) {
        let scale = timeline.scale, height = bounds.height, scrollY = timeline.scrollY
        if let frame = timeline.snapFrame {
            snapLayer.isHidden = false
            snapLayer.frame = CGRect(x: CGFloat(scale.x(ofFrame: frame)).rounded() - 0.5, y: 0, width: 1, height: height)
        } else {
            snapLayer.isHidden = true
        }
        if let frame = timeline.bladeFrame {
            bladeLayer.isHidden = false
            bladeLayer.frame = CGRect(x: CGFloat(scale.x(ofFrame: frame)).rounded() - 0.5, y: 0, width: 1, height: height)
        } else {
            bladeLayer.isHidden = true
        }
        if let rect = timeline.marqueeRect {
            marqueeLayer.isHidden = false
            marqueeLayer.frame = rect.offsetBy(dx: 0, dy: -scrollY)
        } else {
            marqueeLayer.isHidden = true
        }
        let ghosts = timeline.dropGhosts
        while ghostLayers.count < ghosts.count {
            let layer = CALayer()
            layer.cornerRadius = 4
            layer.borderWidth = 1.5
            overlay.insertSublayer(layer, below: playheadLayer)
            ghostLayers.append(layer)
        }
        for (index, layer) in ghostLayers.enumerated() {
            guard index < ghosts.count else { layer.isHidden = true; continue }
            let ghost = ghosts[index]
            layer.isHidden = false
            layer.frame = ghost.rect.offsetBy(dx: 0, dy: -scrollY)
            let color = ghost.valid ? (ghost.kind == .video ? timeline.colors.videoClip : timeline.colors.audioClip) : timeline.colors.offline
            layer.backgroundColor = color.withAlphaComponent(0.55).cgColor
            layer.borderColor = NSColor.white.withAlphaComponent(0.8).cgColor
        }
    }

    func placePlayhead(x: CGFloat, colors: TimelineColors) {
        playheadLayer.frame = CGRect(x: x.rounded() - 0.5, y: 0, width: 1, height: bounds.height)
        playheadLayer.isHidden = x < -1 || x > bounds.width + 1
    }

    // MARK: Hit testing

    enum Hit: Equatable {
        case clip(String, ClipZone)
        case transition(String, TransitionZone)
        case empty(TrackLayout.Zone)
    }

    /// What's under a point (view coordinates).
    func hit(_ point: CGPoint, timeline: TimelineView) -> Hit {
        let project = timeline.session.project
        // Transitions sit over the cut between their clips.
        for (id, rect) in transitionRects {
            if let zone = TimelineHitTesting.transitionZone(at: point, rect: rect) { return .transition(id, zone) }
        }
        for (id, rect) in clipRects where rect.insetBy(dx: 0, dy: -1).contains(point) {
            guard let clip = project.clip(id) else { continue }
            let ppf = timeline.scale.pixelsPerFrame
            // The rect may be cut short off screen: zones use the clip's real extent.
            let x0 = CGFloat(timeline.scale.x(ofFrame: clip.start)), x1 = CGFloat(timeline.scale.x(ofFrame: clip.end))
            let full = CGRect(x: x0, y: rect.minY, width: x1 - x0, height: rect.height)
            let handles = timeline.session.selection.clips.contains(id) || timeline.hoveredClip == id
            let zone = TimelineHitTesting.clipZone(at: point, rect: full, fadeIn: handles ? CGFloat(Double(clip.fadeIn) * ppf) : -1000,
                                                   fadeOut: handles ? CGFloat(Double(clip.fadeOut) * ppf) : -1000) ?? .body
            if !handles, zone == .fadeIn || zone == .fadeOut { return .clip(id, .body) }
            return .clip(id, zone)
        }
        return .empty(timeline.trackLayout.zone(atY: point.y + timeline.scrollY))
    }

    // MARK: Events (forwarded to the timeline)

    override func mouseDown(with event: NSEvent) { timeline?.clipMouseDown(event) }
    override func mouseDragged(with event: NSEvent) { timeline?.clipMouseDragged(event) }
    override func mouseUp(with event: NSEvent) { timeline?.clipMouseUp(event) }
    override func mouseMoved(with event: NSEvent) { timeline?.clipMouseMoved(event) }
    override func mouseExited(with event: NSEvent) { timeline?.clipMouseExited(event) }
    override func scrollWheel(with event: NSEvent) { timeline?.scrollWheel(with: event) }
    override func magnify(with event: NSEvent) { timeline?.magnify(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { timeline?.clipMenu(for: event) }

    private var trackingArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: Drops

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { timeline?.dragUpdated(sender) ?? [] }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { timeline?.dragUpdated(sender) ?? [] }
    override func draggingExited(_ sender: NSDraggingInfo?) { timeline?.dragExited() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { timeline?.performDrop(sender) ?? false }

    // MARK: Accessibility

    private var accessibilityCache: [NSAccessibilityElement]?
    func invalidateAccessibility() { accessibilityCache = nil }

    override func accessibilityChildren() -> [Any]? {
        guard let timeline else { return nil }
        if let accessibilityCache { return accessibilityCache }
        let project = timeline.session.project
        let elements = clipRects.sorted { $0.value.minX < $1.value.minX }.compactMap { id, rect -> NSAccessibilityElement? in
            guard let address = project.address(ofClip: id) else { return nil }
            let clip = project[clip: address]
            let track = project[track: address.track]
            let name = project.media(clip.mediaID)?.name ?? "Missing media"
            let fps = project.settings.fps
            let element = NSAccessibilityElement()
            element.setAccessibilityRole(.button)
            element.setAccessibilityLabel("\(name), \(track.name), \(Timecode.string(clip.start, fps: fps)) to \(Timecode.string(clip.end, fps: fps))\(clip.enabled ? "" : ", disabled")")
            element.setAccessibilitySelected(timeline.session.selection.clips.contains(id))
            element.setAccessibilityParent(self)
            element.setAccessibilityFrameInParentSpace(convert(rect, to: nil).offsetBy(dx: 0, dy: 0))
            if let window { element.setAccessibilityFrame(window.convertToScreen(convert(rect, to: nil))) }
            return element
        }
        accessibilityCache = elements
        return elements
    }
}

/// A drag's effect on what's drawn, before it commits.
struct TimelineDragPreview {
    /// Clips drawn somewhere else (the moving group).
    var moving: Set<String> = []
    /// Where they're drawn.
    var placed: [(Clip, TrackAddress)] = []
    /// Option-drag: the originals stay and copies follow the pointer.
    var duplicate = false
    /// Clips drawn changed in place (trims, fades).
    var adjusted: [String: Clip] = [:]
    /// Clips a ripple moves, with their tracks: drawn even if they were off screen.
    var shifted: [(Clip, TrackAddress)] = []
    var transitionDuration: [String: Int] = [:]
}
