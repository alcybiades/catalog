import AppKit

/// Where a clip's picture lands in the frame, as `CompositionBuilder` places
/// it: the source (upright, `sourceSize` pixels) fit inside the frame,
/// scaled and rotated about the frame's centre, then offset. Coordinates
/// are pixels with the origin top-left and y down, in both spaces.
struct ClipGeometry: Equatable {
    let renderSize: CGSize
    let sourceSize: CGSize
    let crop: Crop
    let position: Offset
    let scale: Double
    let rotation: Double

    init(renderSize: CGSize, sourceSize: CGSize, clip: Clip) {
        self.renderSize = renderSize
        self.sourceSize = CGSize(width: max(sourceSize.width, 1), height: max(sourceSize.height, 1))
        crop = clip.crop
        position = clip.position
        scale = clip.scale
        rotation = clip.rotation
    }

    var fit: CGFloat { min(renderSize.width / sourceSize.width, renderSize.height / sourceSize.height) }
    /// Where the source's centre lands.
    var anchor: CGPoint {
        CGPoint(x: renderSize.width / 2 + position.x * renderSize.width, y: renderSize.height / 2 + position.y * renderSize.height)
    }

    func frame(fromSource point: CGPoint) -> CGPoint {
        let k = fit * scale
        let x = (point.x - sourceSize.width / 2) * k, y = (point.y - sourceSize.height / 2) * k
        let angle = rotation * .pi / 180
        return CGPoint(x: anchor.x + x * cos(angle) - y * sin(angle), y: anchor.y + x * sin(angle) + y * cos(angle))
    }

    func source(fromFrame point: CGPoint) -> CGPoint {
        let k = fit * scale
        guard k > 0 else { return .zero }
        let dx = point.x - anchor.x, dy = point.y - anchor.y
        let angle = -rotation * .pi / 180
        let x = dx * cos(angle) - dy * sin(angle), y = dx * sin(angle) + dy * cos(angle)
        return CGPoint(x: x / k + sourceSize.width / 2, y: y / k + sourceSize.height / 2)
    }

    /// The visible (cropped) part of the source, in source pixels.
    var cropRect: CGRect {
        CGRect(x: crop.left * sourceSize.width, y: crop.top * sourceSize.height,
               width: (1 - crop.left - crop.right) * sourceSize.width, height: (1 - crop.top - crop.bottom) * sourceSize.height)
    }

    /// Corners of a source rectangle in the frame: top-left, top-right, bottom-right, bottom-left.
    func corners(of rect: CGRect) -> [CGPoint] {
        [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
         CGPoint(x: rect.maxX, y: rect.maxY), CGPoint(x: rect.minX, y: rect.maxY)].map(frame(fromSource:))
    }

    var visibleCorners: [CGPoint] { corners(of: cropRect) }
    var fullCorners: [CGPoint] { corners(of: CGRect(origin: .zero, size: sourceSize)) }

    // MARK: Gestures

    /// The position after dragging the picture by `delta` frame pixels.
    func moved(by delta: CGVector) -> Offset {
        Offset(x: position.x + delta.dx / renderSize.width, y: position.y + delta.dy / renderSize.height)
    }

    /// The scale after a corner moves from `start` to `point` (frame pixels),
    /// uniformly about the anchor; at least 0.01.
    func scaled(from start: CGPoint, to point: CGPoint) -> Double {
        let a = hypot(start.x - anchor.x, start.y - anchor.y)
        guard a > 0.5 else { return scale }
        return max(0.01, scale * hypot(point.x - anchor.x, point.y - anchor.y) / a)
    }

    enum Edge: CaseIterable { case left, top, right, bottom }

    /// The crop after dragging `edge` to frame point `point`: each side
    /// stays within 0..<1 and leaves at least 2% of the picture.
    func cropped(_ edge: Edge, to point: CGPoint) -> Crop {
        let p = source(fromFrame: point)
        var crop = self.crop
        let minimum = 0.02
        switch edge {
        case .left: crop.left = min(max(0, p.x / sourceSize.width), 1 - crop.right - minimum)
        case .right: crop.right = min(max(0, 1 - p.x / sourceSize.width), 1 - crop.left - minimum)
        case .top: crop.top = min(max(0, p.y / sourceSize.height), 1 - crop.bottom - minimum)
        case .bottom: crop.bottom = min(max(0, 1 - p.y / sourceSize.height), 1 - crop.top - minimum)
        }
        return crop
    }

    /// The middle of a cropped edge, in the frame.
    func handle(for edge: Edge) -> CGPoint {
        let r = cropRect
        let point: CGPoint
        switch edge {
        case .left: point = CGPoint(x: r.minX, y: r.midY)
        case .right: point = CGPoint(x: r.maxX, y: r.midY)
        case .top: point = CGPoint(x: r.midX, y: r.minY)
        case .bottom: point = CGPoint(x: r.midX, y: r.maxY)
        }
        return frame(fromSource: point)
    }
}

/// On-screen handles for the selected video clip under the playhead: drag
/// the picture to move it, a corner to scale it; in crop mode, drag an
/// edge to crop. Each drag is one undo step (`EditorSession.beginUndoGroup`),
/// previewed live as it goes.
final class TransformOverlay: NSView {
    let session: EditorSession
    /// Where the frame sits in this view (flipped coordinates).
    var pictureRect: CGRect = .zero { didSet { if pictureRect != oldValue { needsDisplay = true } } }
    var cropMode = false { didSet { needsDisplay = true; window?.invalidateCursorRects(for: self) } }

    private enum Drag {
        case move(start: CGPoint, origin: Offset)
        case scale(start: CGPoint, geometry: ClipGeometry)
        case crop(ClipGeometry.Edge)
    }
    private var drag: Drag?
    private var target: (clip: Clip, geometry: ClipGeometry)?

    init(session: EditorSession) {
        self.session = session
        super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// The selected clip on the highest video track under the playhead, if any.
    static func target(in session: EditorSession) -> (clip: Clip, geometry: ClipGeometry)? {
        let project = session.project
        guard !session.selection.clips.isEmpty else { return nil }
        for track in project.videoTracks.reversed() where !track.hidden {
            guard let index = track.clipIndex(at: session.playhead) else { continue }
            let clip = track.clips[index]
            guard session.selection.clips.contains(clip.id), let media = project.media(clip.mediaID), media.hasVideo else { continue }
            let geometry = ClipGeometry(renderSize: project.settings.renderSize, sourceSize: media.size.cgSize, clip: clip)
            return (clip, geometry)
        }
        return nil
    }

    /// Re-reads the selection and the clip (after an edit, a move of the playhead).
    func refresh() {
        target = Self.target(in: session)
        needsDisplay = true
        window?.invalidateCursorRects(for: self)
    }

    private var pixelScale: CGFloat {
        guard let target else { return 1 }
        return pictureRect.width / max(1, target.geometry.renderSize.width)
    }

    private func view(_ point: CGPoint) -> CGPoint {
        CGPoint(x: pictureRect.minX + point.x * pixelScale, y: pictureRect.minY + point.y * pixelScale)
    }

    private func frame(_ point: CGPoint) -> CGPoint {
        let k = max(pixelScale, 0.0001)
        return CGPoint(x: (point.x - pictureRect.minX) / k, y: (point.y - pictureRect.minY) / k)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let target, pictureRect.width > 0 else { return }
        let geometry = target.geometry
        let accent = NSColor.controlAccentColor
        if cropMode {
            // The whole source, dashed; the kept part, solid; a handle on each edge.
            let full = path(geometry.fullCorners)
            full.setLineDash([4, 3], count: 2, phase: 0)
            NSColor.white.withAlphaComponent(0.55).setStroke()
            full.lineWidth = 1
            full.stroke()
            let visible = path(geometry.visibleCorners)
            accent.setStroke()
            visible.lineWidth = 1.5
            visible.stroke()
            for edge in ClipGeometry.Edge.allCases { drawHandle(at: view(geometry.handle(for: edge)), bar: edge == .left || edge == .right ? .vertical : .horizontal) }
        } else {
            let visible = path(geometry.visibleCorners)
            accent.setStroke()
            visible.lineWidth = 1.5
            visible.stroke()
            for corner in geometry.visibleCorners { drawHandle(at: view(corner), bar: nil) }
            // The anchor.
            let anchor = view(geometry.anchor)
            let cross = NSBezierPath()
            cross.move(to: NSPoint(x: anchor.x - 6, y: anchor.y)); cross.line(to: NSPoint(x: anchor.x + 6, y: anchor.y))
            cross.move(to: NSPoint(x: anchor.x, y: anchor.y - 6)); cross.line(to: NSPoint(x: anchor.x, y: anchor.y + 6))
            accent.setStroke()
            cross.lineWidth = 1
            cross.stroke()
        }
    }

    private func path(_ points: [CGPoint]) -> NSBezierPath {
        let path = NSBezierPath()
        for (index, point) in points.enumerated() {
            let p = view(point)
            if index == 0 { path.move(to: p) } else { path.line(to: p) }
        }
        path.close()
        return path
    }

    private enum Bar { case vertical, horizontal }

    private func drawHandle(at point: CGPoint, bar: Bar?) {
        let rect: NSRect
        switch bar {
        case .vertical?: rect = NSRect(x: point.x - 3, y: point.y - 9, width: 6, height: 18)
        case .horizontal?: rect = NSRect(x: point.x - 9, y: point.y - 3, width: 18, height: 6)
        case nil: rect = NSRect(x: point.x - 5, y: point.y - 5, width: 10, height: 10)
        }
        let shape = NSBezierPath(roundedRect: rect, xRadius: 2, yRadius: 2)
        NSColor.white.setFill()
        shape.fill()
        NSColor.controlAccentColor.setStroke()
        shape.lineWidth = 1.5
        shape.stroke()
    }

    // MARK: Hit testing and dragging

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard target != nil, let superview else { return nil }
        let local = convert(point, from: superview)
        return part(at: local) != nil ? self : nil
    }

    private enum Part { case corner(Int), edge(ClipGeometry.Edge), body }

    private func part(at point: CGPoint) -> Part? {
        guard let target else { return nil }
        let geometry = target.geometry
        let reach: CGFloat = 9
        if cropMode {
            for edge in ClipGeometry.Edge.allCases where hypot(view(geometry.handle(for: edge)).x - point.x, view(geometry.handle(for: edge)).y - point.y) < reach + 3 {
                return .edge(edge)
            }
        } else {
            for (index, corner) in geometry.visibleCorners.enumerated() {
                let p = view(corner)
                if hypot(p.x - point.x, p.y - point.y) < reach { return .corner(index) }
            }
        }
        return path(geometry.visibleCorners).contains(point) ? .body : nil
    }

    override func resetCursorRects() {
        guard let target else { return }
        let geometry = target.geometry
        if cropMode {
            for edge in ClipGeometry.Edge.allCases {
                let p = view(geometry.handle(for: edge))
                addCursorRect(NSRect(x: p.x - 10, y: p.y - 10, width: 20, height: 20),
                              cursor: edge == .left || edge == .right ? .resizeLeftRight : .resizeUpDown)
            }
        } else {
            for corner in geometry.visibleCorners {
                let p = view(corner)
                addCursorRect(NSRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16), cursor: .crosshair)
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        refresh()
        guard let target, !session.isReadOnly else { return }
        let point = convert(event.locationInWindow, from: nil)
        switch part(at: point) {
        case .corner?:
            drag = .scale(start: frame(point), geometry: target.geometry)
            session.beginUndoGroup("Scale")
        case .edge(let edge)?:
            drag = .crop(edge)
            session.beginUndoGroup("Crop")
        case .body?:
            if cropMode { return }
            drag = .move(start: frame(point), origin: target.clip.position)
            session.beginUndoGroup("Move")
            NSCursor.closedHand.push()
        case nil:
            return
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let drag, let target else { return }
        let point = frame(convert(event.locationInWindow, from: nil))
        var properties = ClipProperties()
        switch drag {
        case .move(let start, let origin):
            var geometry = target.geometry
            geometry = ClipGeometry(renderSize: geometry.renderSize, sourceSize: geometry.sourceSize, clip: { var c = target.clip; c.position = origin; return c }())
            var offset = geometry.moved(by: CGVector(dx: point.x - start.x, dy: point.y - start.y))
            // Snap back to centre within a few pixels, as Resolve does.
            if abs(offset.x * geometry.renderSize.width) < 4 / pixelScale { offset.x = 0 }
            if abs(offset.y * geometry.renderSize.height) < 4 / pixelScale { offset.y = 0 }
            properties.position = offset
        case .scale(let start, let geometry):
            properties.scale = (geometry.scaled(from: start, to: point) * 1000).rounded() / 1000
        case .crop(let edge):
            properties.crop = target.geometry.cropped(edge, to: point)
        }
        _ = try? session.apply(.setClip(id: target.clip.id, properties: properties))
        refresh()
    }

    override func mouseUp(with event: NSEvent) {
        if case .move? = drag { NSCursor.pop() }
        if drag != nil { session.endUndoGroup() }
        drag = nil
        refresh()
    }
}
