import AppKit
import QuartzCore

// The timeline's chrome: the ruler, the track headers, the timecode corner
// and the scroll bars. They draw from the timeline's state and forward
// gestures to it.

/// Timecode ticks that adapt to the zoom (frame ticks when close), with the
/// playhead's head. Click to jump; drag to scrub.
final class TimelineRulerView: NSView {
    weak var timeline: TimelineView?
    private let head = CAShapeLayer()
    // Drawn with layers, not draw(_:): a backing store redrawn every frame
    // of a scroll waits on the render server; a shape layer's path doesn't.
    private let majorTicks = CAShapeLayer()
    private let minorTicks = CAShapeLayer()
    private let hairline = CALayer()
    private var labels: [CALayer] = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        for sub in [minorTicks, majorTicks, hairline, head] as [CALayer] { root.addSublayer(sub) }
        let path = CGMutablePath()
        // A pentagon pointing down at the playhead, as in Resolve.
        path.addLines(between: [CGPoint(x: -6, y: 0), CGPoint(x: 6, y: 0), CGPoint(x: 6, y: 8), CGPoint(x: 0, y: 14), CGPoint(x: -6, y: 8)])
        path.closeSubpath()
        head.path = path
        setAccessibilityRole(.ruler)
        setAccessibilityLabel("Timeline ruler")
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func placePlayhead(x: CGFloat, colors: TimelineColors) {
        head.fillColor = colors.playhead.cgColor
        head.position = CGPoint(x: x.rounded(), y: bounds.height - 14)
        head.isHidden = x < -8 || x > bounds.width + 8
    }

    /// Lays out the ticks and labels for the timeline's current zoom and scroll.
    func render(_ timeline: TimelineView) {
        let colors = timeline.colors
        let height = bounds.height
        layer?.backgroundColor = colors.ruler.cgColor
        hairline.backgroundColor = colors.hairline.cgColor
        hairline.frame = CGRect(x: 0, y: height - 1, width: bounds.width, height: 1)
        let scale = timeline.scale
        let fps = timeline.fps
        let ticks = RulerTicks.select(pixelsPerFrame: scale.pixelsPerFrame, fps: fps)
        let visible = scale.visibleFrames(width: Double(bounds.width))
        // Labels may start left of the view: widen the range by a label's width.
        let pad = Int(120 / scale.pixelsPerFrame) + 1
        let major = CGMutablePath(), minor = CGMutablePath()
        var labelIndex = 0
        for (frame, isMajor) in ticks.ticks(in: max(0, visible.lowerBound - pad)..<visible.upperBound) {
            let x = CGFloat(scale.x(ofFrame: frame)).rounded() + 0.5
            if isMajor {
                major.move(to: CGPoint(x: x, y: height - 1))
                major.addLine(to: CGPoint(x: x, y: height - 12))
                if let image = timeline.textImages.image(Timecode.string(frame, fps: fps), size: 9.5, color: colors.secondaryText) {
                    let label = labelLayer(labelIndex)
                    labelIndex += 1
                    label.contents = image.image
                    label.contentsScale = timeline.textImages.scale
                    label.frame = CGRect(x: x + 3, y: 4, width: image.size.width, height: image.size.height)
                }
            } else {
                let half = ticks.minor < ticks.major && frame % max(1, ticks.major / 2) == 0
                minor.move(to: CGPoint(x: x, y: height - 1))
                minor.addLine(to: CGPoint(x: x, y: height - (half ? 8 : 5)))
            }
        }
        for index in labelIndex..<labels.count { labels[index].isHidden = true }
        for (shape, path) in [(majorTicks, major), (minorTicks, minor)] {
            shape.frame = bounds
            shape.path = path
            shape.lineWidth = 1
            shape.strokeColor = colors.tick.cgColor
        }
    }

    private func labelLayer(_ index: Int) -> CALayer {
        if index < labels.count { labels[index].isHidden = false; return labels[index] }
        let label = CALayer()
        label.contentsGravity = .topLeft
        layer?.insertSublayer(label, below: head)
        labels.append(label)
        return label
    }

    override func mouseDown(with event: NSEvent) { timeline?.rulerMouseDown(event) }
    override func mouseDragged(with event: NSEvent) { timeline?.rulerMouseDragged(event) }
    override func mouseUp(with event: NSEvent) { timeline?.rulerMouseUp(event) }
    override func scrollWheel(with event: NSEvent) { timeline?.scrollWheel(with: event) }
    override func magnify(with event: NSEvent) { timeline?.magnify(with: event) }
}

/// The playhead's timecode, large, as Resolve shows it over the headers.
final class TimelineCornerView: NSView {
    weak var timeline: TimelineView?
    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        guard let timeline else { return }
        let colors = timeline.colors
        colors.ruler.setFill()
        bounds.fill()
        colors.hairline.setFill()
        NSRect(x: 0, y: bounds.height - 1, width: bounds.width, height: 1).fill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
        let text = Timecode.string(timeline.session.playhead, fps: timeline.fps) as NSString
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 15, weight: .medium), .foregroundColor: colors.playhead,
        ]
        let size = text.size(withAttributes: attributes)
        text.draw(at: NSPoint(x: 10, y: (bounds.height - size.height) / 2), withAttributes: attributes)
        // The tool and snapping, small, at the right.
        let session = timeline.session
        let small: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 9, weight: .semibold), .foregroundColor: colors.secondaryText]
        let status = "\(session.tool == .blade ? "BLADE" : "SELECT")  \(session.snapping ? "SNAP" : "")" as NSString
        let statusSize = status.size(withAttributes: small)
        status.draw(at: NSPoint(x: bounds.width - statusSize.width - 8, y: (bounds.height - statusSize.height) / 2), withAttributes: small)
    }

    override func scrollWheel(with event: NSEvent) { timeline?.scrollWheel(with: event) }
}

/// A plain fill (the corner under the headers).
final class TimelineFillView: NSView {
    var fill: NSColor = .clear { didSet { needsDisplay = true } }
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }
    required init?(coder: NSCoder) { fatalError() }
    override func draw(_ dirtyRect: NSRect) {
        fill.setFill()
        bounds.fill()
    }
}

/// A thin scroll bar: a knob showing the visible part; drag it, or click
/// the track to jump there.
final class TimelineScrollBar: NSView {
    let vertical: Bool
    var onScroll: ((Double) -> Void)?
    var colors = TimelineColors.current { didSet { needsDisplay = true } }
    private(set) var proportion = 1.0
    private(set) var position = 0.0
    private var dragOffset: Double?
    /// The knob is a layer, so scrolling never redraws the bar.
    private let knob = CALayer()

    init(vertical: Bool) {
        self.vertical = vertical
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        layer?.addSublayer(knob)
        setAccessibilityRole(.scrollBar)
        setAccessibilityOrientation(vertical ? .vertical : .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func set(proportion: Double, position: Double) {
        let p = min(max(proportion, 0), 1), q = min(max(position, 0), 1)
        guard abs(p - self.proportion) > 1e-6 || abs(q - self.position) > 1e-6 else { return }
        self.proportion = p
        self.position = q
        placeKnob()
        setAccessibilityValue(q)
    }

    private func placeKnob() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        knob.isHidden = proportion >= 0.999
        var rect = knobRect
        // The layer tree isn't flipped: convert from the view's flipped coordinates.
        if !(layer?.isGeometryFlipped ?? false) { rect.origin.y = bounds.height - rect.maxY }
        knob.frame = rect
        knob.cornerRadius = min(rect.width, rect.height) / 2
        knob.backgroundColor = colors.text.withAlphaComponent(colors.isDark ? 0.32 : 0.3).cgColor
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        placeKnob()
    }

    private var length: CGFloat { vertical ? bounds.height : bounds.width }
    private var knobLength: CGFloat { max(24, length * CGFloat(proportion)) }

    private var knobRect: NSRect {
        let start = (length - knobLength) * CGFloat(position)
        return vertical ? NSRect(x: 2.5, y: start + 2, width: bounds.width - 5, height: knobLength - 4)
                        : NSRect(x: start + 2, y: 2.5, width: knobLength - 4, height: bounds.height - 5)
    }

    override func draw(_ dirtyRect: NSRect) {
        colors.header.setFill()
        bounds.fill()
        colors.hairline.setFill()
        (vertical ? NSRect(x: 0, y: 0, width: 1, height: bounds.height) : NSRect(x: 0, y: 0, width: bounds.width, height: 1)).fill()
        placeKnob()
    }

    private func coordinate(_ event: NSEvent) -> CGFloat {
        let point = convert(event.locationInWindow, from: nil)
        return vertical ? point.y : point.x
    }

    override func mouseDown(with event: NSEvent) {
        guard proportion < 0.999 else { return }
        let c = coordinate(event)
        let knob = knobRect
        let start = vertical ? knob.minY : knob.minX, end = vertical ? knob.maxY : knob.maxX
        if c >= start, c <= end {
            dragOffset = Double(c - start)
        } else {
            dragOffset = Double(knobLength / 2)
            mouseDragged(with: event)
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragOffset else { return }
        let travel = length - knobLength
        guard travel > 0 else { return }
        onScroll?((Double(coordinate(event)) - dragOffset) / Double(travel))
    }

    override func mouseUp(with event: NSEvent) { dragOffset = nil }
}

/// Track headers: the destination-track badge (V1, A1…), name, clip count,
/// lock and hide/mute, plus "+" rows to add tracks. Drag a track's outer
/// edge to change its height.
final class TimelineHeaderView: NSView {
    weak var timeline: TimelineView?
    /// Every header drawn once, at full height, into an image; scrolling
    /// only moves the layer showing it (a view's backing store would redraw
    /// newly exposed strips while scrolling).
    private let content = CALayer()
    private var contentDirty = true
    private var drawnSize = CGSize.zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        let root = CALayer()
        root.isGeometryFlipped = true
        root.masksToBounds = true
        layer = root
        wantsLayer = true
        content.anchorPoint = .zero
        root.addSublayer(content)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Track headers")
    }

    override var needsDisplay: Bool {
        get { super.needsDisplay }
        set {
            super.needsDisplay = newValue
            if newValue { contentDirty = true; reposition() }
        }
    }

    /// Redraws the headers if they changed, and moves them to the timeline's vertical scroll.
    func reposition() {
        guard let timeline else { return }
        let size = CGSize(width: bounds.width, height: max(timeline.trackLayout.height, bounds.height))
        if contentDirty || size != drawnSize { redraw(size) }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        content.frame = CGRect(origin: CGPoint(x: 0, y: -timeline.scrollY), size: size)
        layer?.backgroundColor = timeline.colors.header.cgColor
        CATransaction.commit()
    }

    private func redraw(_ size: CGSize) {
        contentDirty = false
        drawnSize = size
        let scale = window?.backingScaleFactor ?? 2
        guard size.width >= 1, size.height >= 1,
              let context = CGContext(data: nil, width: Int(size.width * scale), height: Int(size.height * scale), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return }
        context.scaleBy(x: scale, y: scale)
        // Flip so drawing reads top-down, as the view's own coordinates do.
        context.translateBy(x: 0, y: size.height)
        context.scaleBy(x: 1, y: -1)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
        drawContent(CGRect(origin: .zero, size: size))
        NSGraphicsContext.restoreGraphicsState()
        content.contents = context.makeImage()
        content.contentsScale = scale
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    enum Part: Equatable {
        case target(TrackLayout.Row)
        case lock(TrackLayout.Row)
        /// Hide (video) or mute (audio).
        case visibility(TrackLayout.Row)
        case resize(TrackLayout.Row)
        case row(TrackLayout.Row)
        case add(TrackKind)
    }

    private func rects(for row: TrackLayout.Row, y: CGFloat) -> (badge: NSRect, lock: NSRect, visibility: NSRect) {
        let mid = y + min(row.height, 40) / 2
        let badge = NSRect(x: 8, y: mid - 9, width: 28, height: 18)
        let lock = NSRect(x: bounds.width - 26, y: mid - 9, width: 18, height: 18)
        let visibility = NSRect(x: bounds.width - 48, y: mid - 9, width: 18, height: 18)
        return (badge, lock, visibility)
    }

    func part(at point: NSPoint) -> Part? {
        guard let timeline else { return nil }
        let y = point.y + timeline.scrollY
        let layout = timeline.trackLayout
        switch layout.zone(atY: y) {
        case .newVideoTrack:
            return y >= layout.rows.first.map { $0.y - TrackLayout.addRowHeight } ?? 0 ? .add(.video) : nil
        case .newAudioTrack:
            return y < layout.height ? .add(.audio) : nil
        case .divider:
            return nil
        case .track(let row):
            // The edge away from the divider resizes.
            if row.kind == .video, y - row.y < 4 { return .resize(row) }
            if row.kind == .audio, row.maxY - y < 4 { return .resize(row) }
            let r = rects(for: row, y: row.y - timeline.scrollY)
            if r.badge.insetBy(dx: -3, dy: -3).contains(point) { return .target(row) }
            if r.lock.insetBy(dx: -2, dy: -2).contains(point) { return .lock(row) }
            if r.visibility.insetBy(dx: -2, dy: -2).contains(point) { return .visibility(row) }
            return .row(row)
        }
    }

    /// Draws every header in content coordinates (`area` is the content view's bounds).
    func drawContent(_ area: NSRect) {
        guard let timeline else { return }
        let colors = timeline.colors
        let project = timeline.session.project
        let scrollY: CGFloat = 0
        let bounds = area
        colors.header.setFill()
        bounds.fill()
        let nameFont = NSFont.systemFont(ofSize: 11, weight: .semibold)
        let smallFont = NSFont.systemFont(ofSize: 9.5)
        let badgeFont = NSFont.systemFont(ofSize: 10, weight: .bold)
        for row in timeline.trackLayout.rows {
            let y = row.y - scrollY
            guard y + row.height > 0, y < bounds.height, project.tracks(row.kind).indices.contains(row.index) else { continue }
            let track = project[track: row.address]
            let targeted = row.kind == .video
                ? (timeline.session.targetVideoTrack ?? project.videoTracks.first?.id) == track.id
                : (timeline.session.targetAudioTrack ?? project.audioTracks.first?.id) == track.id
            (track.locked ? colors.rowLocked : colors.header).setFill()
            NSRect(x: 0, y: y, width: bounds.width, height: row.height).fill()
            colors.hairline.setFill()
            NSRect(x: 0, y: row.kind == .video ? y : y + row.height - 1, width: bounds.width, height: 1).fill()
            let r = rects(for: row, y: y)
            // The destination badge: filled when this track is the target.
            let code = "\(row.kind == .video ? "V" : "A")\(row.index + 1)"
            let badgePath = NSBezierPath(roundedRect: r.badge, xRadius: 3, yRadius: 3)
            if targeted {
                colors.playhead.setFill()
                badgePath.fill()
            } else {
                colors.hairline.setStroke()
                badgePath.lineWidth = 1
                badgePath.stroke()
            }
            let badgeAttributes: [NSAttributedString.Key: Any] = [.font: badgeFont, .foregroundColor: targeted ? NSColor.white : colors.secondaryText]
            let codeSize = (code as NSString).size(withAttributes: badgeAttributes)
            (code as NSString).draw(at: NSPoint(x: r.badge.midX - codeSize.width / 2, y: r.badge.midY - codeSize.height / 2), withAttributes: badgeAttributes)
            // Name and clip count.
            let name = track.name == code || track.name.isEmpty ? (row.kind == .video ? "Video \(row.index + 1)" : "Audio \(row.index + 1)") : track.name
            let nameAttributes: [NSAttributedString.Key: Any] = [.font: nameFont, .foregroundColor: colors.text.withAlphaComponent(track.locked ? 0.5 : 0.92)]
            let nameX = r.badge.maxX + 8, nameWidth = r.visibility.minX - nameX - 4
            let nameSize = (name as NSString).size(withAttributes: nameAttributes)
            let twoLines = row.height >= 40
            let nameY = twoLines ? r.badge.midY - nameSize.height + 1 : r.badge.midY - nameSize.height / 2
            (name as NSString).draw(with: NSRect(x: nameX, y: nameY, width: nameWidth, height: nameSize.height),
                                    options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], attributes: nameAttributes)
            if twoLines {
                let count = "\(track.clips.count) clip\(track.clips.count == 1 ? "" : "s")"
                (count as NSString).draw(at: NSPoint(x: nameX, y: r.badge.midY + 1),
                                         withAttributes: [.font: smallFont, .foregroundColor: colors.secondaryText])
            }
            // Lock and hide/mute toggles.
            drawSymbol(track.locked ? "lock.fill" : "lock.open", in: r.lock, color: track.locked ? colors.accent : colors.secondaryText)
            if row.kind == .video {
                drawSymbol(track.hidden ? "eye.slash" : "eye", in: r.visibility, color: track.hidden ? colors.accent : colors.secondaryText)
            } else {
                drawSymbol(track.muted ? "speaker.slash.fill" : "speaker.wave.2", in: r.visibility, color: track.muted ? colors.accent : colors.secondaryText)
            }
        }
        // The divider between video and audio.
        colors.header.blended(withFraction: 0.25, of: .black)!.setFill()
        NSRect(x: 0, y: timeline.trackLayout.dividerY - scrollY, width: bounds.width, height: TrackLayout.dividerHeight).fill()
        // "+" rows to add tracks.
        let addAttributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 10, weight: .medium), .foregroundColor: colors.secondaryText]
        if let top = timeline.trackLayout.rows.first(where: { $0.kind == .video }) ?? timeline.trackLayout.rows.first {
            let y = top.y - TrackLayout.addRowHeight - scrollY
            drawAdd("Add Video Track", y: y, attributes: addAttributes, colors: colors, area: bounds)
        }
        drawAdd("Add Audio Track", y: timeline.trackLayout.height - TrackLayout.addRowHeight - scrollY, attributes: addAttributes, colors: colors, area: bounds)
        colors.hairline.setFill()
        NSRect(x: bounds.width - 1, y: 0, width: 1, height: bounds.height).fill()
    }

    private func drawAdd(_ title: String, y: CGFloat, attributes: [NSAttributedString.Key: Any], colors: TimelineColors, area: NSRect) {
        guard y + TrackLayout.addRowHeight > 0, y < area.height else { return }
        let plus = NSRect(x: 12, y: y + (TrackLayout.addRowHeight - 14) / 2, width: 14, height: 14)
        drawSymbol("plus.circle", in: plus, color: colors.secondaryText)
        let size = (title as NSString).size(withAttributes: attributes)
        (title as NSString).draw(at: NSPoint(x: plus.maxX + 6, y: y + (TrackLayout.addRowHeight - size.height) / 2), withAttributes: attributes)
    }

    /// Tinted symbols, made once per name and colour.
    private static var symbols: [String: NSImage] = [:]

    private func drawSymbol(_ name: String, in rect: NSRect, color: NSColor) {
        let key = "\(name)|\(color.rgbHexString ?? "")|\(color.alphaComponent)"
        let tinted = Self.symbols[key] ?? {
            let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 11, weight: .medium)) ?? NSImage()
            let image = NSImage(size: symbol.size, flipped: false) { bounds in
                symbol.draw(in: bounds)
                color.set()
                bounds.fill(using: .sourceAtop)
                return true
            }
            Self.symbols[key] = image
            return image
        }()
        let size = tinted.size
        let target = NSRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
        tinted.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
    }

    // MARK: Events

    private var resizing: (row: TrackLayout.Row, startY: CGFloat, startHeight: CGFloat)?

    override func mouseDown(with event: NSEvent) {
        guard let timeline else { return }
        window?.makeFirstResponder(timeline)
        let point = convert(event.locationInWindow, from: nil)
        guard let part = part(at: point) else { return }
        let session = timeline.session
        switch part {
        case .target(let row):
            if row.kind == .video { session.targetVideoTrack = row.id } else { session.targetAudioTrack = row.id }
        case .lock(let row):
            guard let track = session.project.track(row.id) else { return }
            timeline.commit(.setTrack(id: row.id, properties: TrackProperties(locked: !track.locked)), actionName: track.locked ? "Unlock Track" : "Lock Track")
        case .visibility(let row):
            guard let track = session.project.track(row.id) else { return }
            if row.kind == .video {
                timeline.commit(.setTrack(id: row.id, properties: TrackProperties(hidden: !track.hidden)), actionName: track.hidden ? "Show Track" : "Hide Track")
            } else {
                timeline.commit(.setTrack(id: row.id, properties: TrackProperties(muted: !track.muted)), actionName: track.muted ? "Unmute Track" : "Mute Track")
            }
        case .resize(let row):
            resizing = (row, point.y, row.height)
        case .row(let row):
            // Selecting a track's header targets it, and selects its clips with ⌘.
            if event.modifierFlags.contains(.command), let track = session.project.track(row.id) {
                session.selection = EditorSelection(clips: Set(track.clips.map(\.id)))
            } else if row.kind == .video {
                session.targetVideoTrack = row.id
            } else {
                session.targetAudioTrack = row.id
            }
        case .add(let kind):
            timeline.commit(.addTrack(kind: kind))
        }
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let timeline, let resizing else { return }
        let point = convert(event.locationInWindow, from: nil)
        let delta = point.y - resizing.startY
        // Video rows grow upward (their top edge moves up), audio rows downward.
        let height = resizing.startHeight + (resizing.row.kind == .video ? -delta : delta)
        timeline.setTrackHeight(min(max(height, TrackLayout.minTrackHeight), TrackLayout.maxTrackHeight), for: resizing.row.id,
                                keepingBottom: resizing.row.kind == .video)
    }

    override func mouseUp(with event: NSEvent) { resizing = nil }

    override func scrollWheel(with event: NSEvent) { timeline?.scrollWheel(with: event) }
    override func menu(for event: NSEvent) -> NSMenu? { timeline?.headerMenu(for: event, part: part(at: convert(event.locationInWindow, from: nil))) }

    private var trackingArea: NSTrackingArea?
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        if case .resize = part(at: convert(event.locationInWindow, from: nil)) {
            NSCursor.resizeUpDown.set()
        } else {
            NSCursor.arrow.set()
        }
    }
}
