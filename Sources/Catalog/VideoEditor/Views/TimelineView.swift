import AppKit
import Observation
import QuartzCore

/// The timeline: a ruler, track headers, clip layers with filmstrips and
/// waveforms, transitions, the playhead and two scroll bars, for a session.
///
/// Custom AppKit, layer-backed. Rendering is coalesced: input and
/// observation only mark what's dirty, and one pass before the run loop
/// sleeps lays out just the visible clips, recycling their layers; images
/// load off the main thread and fill in. Edits made elsewhere (undo, the
/// assistant, the file) animate into place; the user's own drags don't.
///
/// Responder actions (for menus, the toolbar, context menus and keys):
/// `cut:`, `copy:`, `paste:`, `delete:`, `rippleDelete:`, `duplicate:`,
/// `selectAll:`, `splitAtPlayhead:`, `addTransition:`, `toggleLink:`,
/// `toggleClipEnabled:`, `toggleSnapping:`, `selectTool:` (tag 0 Selection,
/// 1 Blade), `zoomTimelineIn:`, `zoomTimelineOut:`, `zoomTimelineToFit:`,
/// `undo:`, `redo:`. These are the editor's only implementations: the editor
/// window hands them here when another part has focus (`commandActions`).
final class TimelineView: NSView, ThemeRefreshing {
    let session: EditorSession

    /// The actions the editor window routes to the timeline from anywhere in it.
    static let commandActions: Set<Selector> = [
        #selector(cut(_:)), #selector(copy(_:)), #selector(paste(_:)), #selector(delete(_:)), #selector(rippleDelete(_:)),
        #selector(duplicate(_:)), #selector(selectAll(_:)), #selector(splitAtPlayhead(_:)), #selector(addTransition(_:)),
        #selector(toggleLink(_:)), #selector(toggleClipEnabled(_:)), #selector(toggleSnapping(_:)), #selector(selectTool(_:)),
        #selector(zoomTimelineIn(_:)), #selector(zoomTimelineOut(_:)), #selector(zoomTimelineToFit(_:)),
    ]

    // MARK: Metrics

    static let headerWidth: CGFloat = 184
    static let rulerHeight: CGFloat = 30
    static let scrollerSize: CGFloat = 11

    // MARK: View state

    /// Time ↔ x in the clip area.
    var scale = TimelineScale(pixelsPerFrame: 2) {
        didSet {
            guard scale != oldValue else { return }
            markDirty([.clips, .ruler, .playhead, .scrollers])
            if scale.pixelsPerFrame != oldValue.pixelsPerFrame { onZoomChange?() }
        }
    }
    /// Called when the zoom changes (the window's zoom buttons follow it).
    var onZoomChange: (() -> Void)?
    /// How far the tracks are scrolled down (content y at the clip area's top).
    var scrollY: CGFloat = 0 {
        didSet { if scrollY != oldValue { markDirty([.clips, .headers, .scrollers]) } }
    }
    /// Heights the user has set, by track id.
    var trackHeights: [String: CGFloat] = [:]
    private(set) var trackLayout = TrackLayout(video: [], audio: [])
    /// Zoomed to fit (or to a scripted zoom) once the view first has a width.
    private var placed = false
    /// A zoom and scroll to use when the view first gets its size (scripting).
    var initialPixelsPerSecond: Double?
    var initialScrollSeconds: Double?

    // MARK: Parts

    let ruler = TimelineRulerView()
    let headers = TimelineHeaderView()
    let clipArea = TimelineClipArea()
    let corner = TimelineCornerView()
    let horizontalScroller = TimelineScrollBar(vertical: false)
    let verticalScroller = TimelineScrollBar(vertical: true)
    private let bottomLeft = TimelineFillView()

    let mediaCache: TimelineMediaCache
    let textImages = TimelineTextImages()
    var colors = TimelineColors.current
    lazy var linkImage: CGImage? = Self.symbolImage("link", pointSize: 9, color: .white)
    lazy var offlineStripes: CGColor = Self.stripes(colors.offline)

    // MARK: Interaction state (view-only previews until a gesture commits)

    var drag: TimelineDrag?
    /// The clip under the pointer, for fade handles and the cursor.
    var hoveredClip: String?
    /// The blade's line while the blade tool hovers a clip.
    var bladeFrame: Int?
    /// Where a drag snapped to, drawn as a line.
    var snapFrame: Int?
    var marqueeRect: CGRect?
    /// Drop previews, in content coordinates.
    var dropGhosts: [TimelineGhost] = []
    /// The clicked clip that anchors ⇧-click range selection.
    var selectionAnchor: String?
    /// Edits this view committed itself, not yet seen on the change stream: they don't animate.
    var pendingDirectEdits = 0
    /// Per-media counters bumped when an image arrives, so only those clips refresh.
    var imageGenerations: [String: Int] = [:]
    /// The direction a trackpad pan locked to when it began.
    var scrollAxis: ScrollAxis?
    /// A ripple trim's preview (the reducer's result), for the frame it was made for.
    var ripplePreview: (key: String, preview: TimelineDragPreview)?

    // MARK: Coalescing

    struct Dirty: OptionSet {
        let rawValue: Int
        static let layout = Dirty(rawValue: 1)
        static let clips = Dirty(rawValue: 2)
        static let ruler = Dirty(rawValue: 4)
        static let headers = Dirty(rawValue: 8)
        static let playhead = Dirty(rawValue: 16)
        static let scrollers = Dirty(rawValue: 32)
        /// The headers' drawing (scrolling them is `.headers`).
        static let headerContent = Dirty(rawValue: 64)
        static let all: Dirty = [.layout, .clips, .ruler, .headers, .headerContent, .playhead, .scrollers]
    }
    private(set) var dirty: Dirty = .all
    private var runLoopObserver: CFRunLoopObserver?
    private var changeTask: Task<Void, Never>?
    /// Called after each render pass with its duration (the sweep's log).
    var onRender: ((CFTimeInterval) -> Void)?

    init(session: EditorSession) {
        self.session = session
        mediaCache = TimelineMediaCache(library: session.library)
        super.init(frame: NSRect(x: 0, y: 0, width: 800, height: 300))
        wantsLayer = true
        layerContentsRedrawPolicy = .never
        for view in [clipArea, ruler, headers, corner, horizontalScroller, verticalScroller, bottomLeft] as [NSView] { addSubview(view) }
        ruler.timeline = self
        headers.timeline = self
        clipArea.timeline = self
        corner.timeline = self
        horizontalScroller.onScroll = { [weak self] position in self?.scrollHorizontally(toPosition: position) }
        verticalScroller.onScroll = { [weak self] position in self?.scrollVertically(toPosition: position) }
        mediaCache.sampleRate = session.project.settings.sampleRate
        mediaCache.onLoaded = { [weak self] media in
            guard let self else { return }
            imageGenerations[media, default: 0] += 1
            markDirty(.clips)
        }
        clipArea.registerForDraggedTypes([EditorPasteboard.media, .fileURL])
        applyTheme()
        rebuildLayout()
        observeSession()
        changeTask = Task { @MainActor [weak self] in
            guard let stream = self?.session.changes() else { return }
            for await change in stream {
                guard let self else { return }
                self.projectChanged(change)
            }
        }
        NotificationCenter.default.addObserver(self, selector: #selector(themeChanged), name: .themeDidChange, object: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        changeTask?.cancel()
        if let runLoopObserver { CFRunLoopRemoveObserver(CFRunLoopGetMain(), runLoopObserver, .commonModes) }
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func becomeFirstResponder() -> Bool { headers.needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { headers.needsDisplay = true; return true }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        installRunLoopObserver()
        let scale = window?.backingScaleFactor ?? 2
        textImages.scale = scale
        mediaCache.backingScale = scale
        markDirty(.all)
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        let scale = window?.backingScaleFactor ?? 2
        if scale != textImages.scale {
            textImages.scale = scale
            textImages.reset()
            mediaCache.backingScale = scale
            mediaCache.reset()
            clipArea.resetLayers()
            markDirty(.all)
        }
    }

    // MARK: Layout of the parts

    var clipAreaSize: CGSize { clipArea.bounds.size }

    override func layout() {
        super.layout()
        let w = bounds.width, h = bounds.height
        let header = Self.headerWidth, ruler = Self.rulerHeight, bar = Self.scrollerSize
        let areaWidth = max(0, w - header - bar), areaHeight = max(0, h - ruler - bar)
        corner.frame = NSRect(x: 0, y: 0, width: header, height: ruler)
        self.ruler.frame = NSRect(x: header, y: 0, width: areaWidth + bar, height: ruler)
        headers.frame = NSRect(x: 0, y: ruler, width: header, height: areaHeight)
        clipArea.frame = NSRect(x: header, y: ruler, width: areaWidth, height: areaHeight)
        verticalScroller.frame = NSRect(x: header + areaWidth, y: ruler, width: bar, height: areaHeight)
        horizontalScroller.frame = NSRect(x: header, y: ruler + areaHeight, width: areaWidth + bar, height: bar)
        bottomLeft.frame = NSRect(x: 0, y: ruler + areaHeight, width: header, height: bar)
        if !placed, areaWidth > 50, areaHeight > 20 {
            placed = true
            if let pps = initialPixelsPerSecond {
                pixelsPerSecond = pps
            } else {
                zoomToFit()
            }
            if let seconds = initialScrollSeconds { scroll(toSeconds: seconds) }
            centreDivider()
        }
        clampScroll()
        markDirty(.all)
        flush()
    }

    /// Rebuilds the track layout from the project and the user's heights.
    func rebuildLayout() {
        let project = session.project
        func height(_ track: Track, _ kind: TrackKind) -> CGFloat {
            trackHeights[track.id] ?? (kind == .video ? TrackLayout.defaultVideoHeight : TrackLayout.defaultAudioHeight)
        }
        trackLayout = TrackLayout(video: project.videoTracks.map { ($0.id, height($0, .video)) },
                             audio: project.audioTracks.map { ($0.id, height($0, .audio)) })
        markDirty(.all)
    }

    /// Scrolls so the divider between video and audio sits mid-view, as Resolve opens.
    func centreDivider() {
        scrollY = trackLayout.dividerY - clipAreaSize.height * 0.55
        clampScroll()
    }

    var maxScrollY: CGFloat { max(0, trackLayout.height - clipAreaSize.height) }

    func clampScroll() {
        scrollY = min(max(0, scrollY), maxScrollY)
        let project = session.project
        let origin = TimelineZoom.clampedOrigin(scale.originFrame, projectFrames: project.duration,
                                                pixelsPerFrame: scale.pixelsPerFrame, width: clipAreaSize.width)
        if origin != scale.originFrame { scale.originFrame = origin }
    }

    // MARK: Zoom and scroll (public for the window and scripting)

    var fps: FrameRate { session.project.settings.fps }

    var pixelsPerSecond: Double {
        get { scale.pixelsPerFrame * fps.framesPerSecond }
        set {
            let range = TimelineZoom.limits(projectFrames: session.project.duration, fps: fps, width: clipAreaSize.width)
            scale.pixelsPerFrame = min(max(newValue / fps.framesPerSecond, range.lowerBound), range.upperBound)
            clampScroll()
        }
    }

    func scroll(toSeconds seconds: Double) {
        scale.originFrame = seconds * fps.framesPerSecond
        clampScroll()
    }

    /// Zooms by `factor` keeping the frame under clip-area x `x` in place.
    func zoom(by factor: Double, aroundX x: Double) {
        scale = TimelineZoom.zoom(scale, by: factor, aroundX: x, projectFrames: session.project.duration, fps: fps, width: clipAreaSize.width)
    }

    /// Zooms around the playhead when it's in view, else the middle.
    func zoomAroundPlayhead(by factor: Double) {
        let x = scale.x(ofFrame: session.playhead)
        let anchor = x >= 0 && x <= clipAreaSize.width ? x : clipAreaSize.width / 2
        zoom(by: factor, aroundX: anchor)
    }

    func zoomToFit() {
        let ppf = TimelineZoom.fit(projectFrames: session.project.duration, fps: fps, width: clipAreaSize.width)
        scale = TimelineScale(pixelsPerFrame: min(ppf, TimelineZoom.maxPixelsPerFrame), originFrame: 0)
    }

    func scrollHorizontally(toPosition position: Double) {
        let maxOrigin = TimelineZoom.maxOrigin(projectFrames: session.project.duration, pixelsPerFrame: scale.pixelsPerFrame, width: clipAreaSize.width)
        scale.originFrame = maxOrigin * min(max(position, 0), 1)
    }

    func scrollVertically(toPosition position: Double) {
        scrollY = maxScrollY * CGFloat(min(max(position, 0), 1))
    }

    /// Scrolls the least needed to show `frame`.
    func reveal(frame: Int) {
        let x = scale.x(ofFrame: frame), width = clipAreaSize.width
        if x < 0 || x > width {
            scale.originFrame = Double(frame) - width * 0.1 / scale.pixelsPerFrame
            clampScroll()
        }
    }

    // MARK: Observation

    private func observeSession() {
        observeChanges()
        withObservationTracking {
            _ = session.playhead
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.markDirty(.playhead)
                self?.reobservePlayhead = true
            }
        }
        withObservationTracking {
            _ = session.selection
            _ = session.tool
            _ = session.snapping
            _ = session.targetVideoTrack
            _ = session.targetAudioTrack
            _ = session.mediaGeneration
            _ = session.offlineMedia
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.markDirty([.clips, .headerContent])
                self?.reobserveState = true
            }
        }
    }
    /// The project changed and the change hasn't come down the stream yet:
    /// hold the clips where they are, so it can animate when it does.
    private var changePending = false

    private func observeChanges() {
        withObservationTracking {
            _ = session.lastChange
        } onChange: { [weak self] in
            MainActor.assumeIsolated {
                self?.changePending = true
                self?.reobserveChanges = true
            }
        }
    }
    private var reobserveChanges = false
    private var reobservePlayhead = false
    private var reobserveState = false

    private func reobserve() {
        if reobserveChanges {
            reobserveChanges = false
            observeChanges()
        }
        if reobservePlayhead {
            reobservePlayhead = false
            withObservationTracking { _ = session.playhead } onChange: { [weak self] in
                MainActor.assumeIsolated {
                    self?.markDirty(.playhead)
                    self?.reobservePlayhead = true
                }
            }
        }
        if reobserveState {
            reobserveState = false
            withObservationTracking {
                _ = session.selection
                _ = session.tool
                _ = session.snapping
                _ = session.targetVideoTrack
                _ = session.targetAudioTrack
                _ = session.mediaGeneration
                _ = session.offlineMedia
            } onChange: { [weak self] in
                MainActor.assumeIsolated {
                    self?.markDirty([.clips, .headerContent])
                    self?.reobserveState = true
                }
            }
        }
    }

    /// A change on the session's stream: an edit, undo, redo or outside change.
    func projectChanged(_ change: ProjectChange) {
        let direct = pendingDirectEdits > 0
        if direct { pendingDirectEdits -= 1 }
        changePending = false
        for id in change.diff.changed(.media) { mediaCache.forget(media: id); imageGenerations[id, default: 0] += 1 }
        if change.diff.settingsChanged { mediaCache.sampleRate = change.new.settings.sampleRate }
        rebuildLayout()
        clampScroll()
        TimelineHarness.log(String(format: "%.3f change %@ (%@)%@", CACurrentMediaTime(), change.actionName, "\(change.reason)", direct ? " direct" : " animated"))
        // The user's own gestures, and inspector or viewer drags applying at
        // pointer rate (one undo group), follow at once rather than animating.
        if direct || drag != nil || change.gesture {
            markDirty(.all)
        } else {
            flush(animation: ChangeAnimation(added: Set(change.diff.added(.clip) + change.diff.added(.transition)),
                                             removed: Set(change.diff.removed(.clip) + change.diff.removed(.transition))))
        }
        clipArea.invalidateAccessibility()
    }

    /// Applies a command the user made in this view (no change animation).
    @discardableResult
    func commit(_ command: EditCommand, actionName: String? = nil) -> EditResult? {
        do {
            pendingDirectEdits += 1
            let result = try session.apply(command, actionName: actionName)
            if result.diff.isEmpty { pendingDirectEdits -= 1 }
            changePending = false
            rebuildLayout()
            flush()
            return result
        } catch {
            pendingDirectEdits -= 1
            NSSound.beep()
            if let error = error as? EditError { session.notice = error.message }
            return nil
        }
    }

    // MARK: Theme

    func applyTheme() {
        colors = TimelineColors.current
        appearance = Theme.palette.appearance
        layer?.backgroundColor = colors.background.cgColor
        mediaCache.waveformColor = colors.waveform.cgColor
        textImages.reset()
        offlineStripes = Self.stripes(colors.offline)
        clipArea.applyColors(colors)
        bottomLeft.fill = colors.header
        for view in [headers, corner, horizontalScroller, verticalScroller, bottomLeft] as [NSView] { view.needsDisplay = true }
        horizontalScroller.colors = colors
        verticalScroller.colors = colors
        clipArea.resetLayers()
        markDirty(.all)
    }

    @objc private func themeChanged() { applyTheme() }

    // MARK: Rendering

    /// Marks parts to redraw on the next pass (before the run loop sleeps).
    func markDirty(_ parts: Dirty) {
        dirty.formUnion(parts)
    }

    private func installRunLoopObserver() {
        guard runLoopObserver == nil, window != nil else { return }
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, 1_000_000) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.flushIfNeeded() }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
        runLoopObserver = observer
    }

    private func flushIfNeeded() {
        if !dirty.isEmpty { flush() }
        reobserve()
    }

    /// Renders everything dirty now. With `animation`, clips move to their
    /// new places, new ones fade in and removed ones fade out.
    func flush(animation: ChangeAnimation? = nil) {
        guard window != nil, clipArea.bounds.width > 0 else { return }
        let started = CACurrentMediaTime()
        var parts = animation == nil ? dirty : Dirty.all
        dirty = []
        if animation == nil, changePending, drag == nil {
            // The project changed but the change hasn't come down the stream:
            // keep the clips where they are so it can animate when it does.
            let held = parts.intersection([.layout, .clips, .headerContent])
            parts.subtract(held)
            dirty = held
        }
        CATransaction.begin()
        if animation != nil {
            CATransaction.setDisableActions(false)
            CATransaction.setAnimationDuration(ChangeAnimation.duration)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(name: .easeOut))
        } else {
            CATransaction.setDisableActions(true)
        }
        if parts.contains(.layout) { clipArea.layoutRows(self) }
        if parts.contains(.clips) || parts.contains(.layout) { clipArea.render(self, animation: animation) }
        if parts.contains(.playhead) { updatePlayhead() }
        if parts.contains(.ruler) { ruler.render(self) }
        if parts.contains(.headerContent) || parts.contains(.layout) { headers.needsDisplay = true }
        if parts.contains(.headers) || parts.contains(.layout) { headers.reposition() }
        if parts.contains(.scrollers) { updateScrollers() }
        CATransaction.commit()
        onRender?(CACurrentMediaTime() - started)
    }

    private func updateScrollers() {
        let width = clipAreaSize.width, project = session.project
        let maxOrigin = TimelineZoom.maxOrigin(projectFrames: project.duration, pixelsPerFrame: scale.pixelsPerFrame, width: width)
        let visible = width / scale.pixelsPerFrame
        horizontalScroller.set(proportion: visible / (maxOrigin + visible), position: maxOrigin > 0 ? scale.originFrame / maxOrigin : 0)
        let height = clipAreaSize.height
        verticalScroller.set(proportion: trackLayout.height > 0 ? Double(min(1, height / trackLayout.height)) : 1,
                             position: maxScrollY > 0 ? Double(scrollY / maxScrollY) : 0)
        verticalScroller.isHidden = false
    }

    private var lastPlayhead = -1
    private func updatePlayhead() {
        let frame = session.playhead
        // During playback keep the playhead in view, paging as Resolve does.
        if let transport = session.transport, transport.isPlaying, drag == nil {
            let x = scale.x(ofFrame: frame), width = clipAreaSize.width
            if transport.rate > 0, x > width * 0.97 {
                scale.originFrame = Double(frame) - width * 0.03 / scale.pixelsPerFrame
                clampScroll()
                clipArea.render(self, animation: nil)
                ruler.render(self)
                updateScrollers()
            } else if transport.rate < 0, x < width * 0.03 {
                scale.originFrame = Double(frame) - width * 0.97 / scale.pixelsPerFrame
                clampScroll()
                clipArea.render(self, animation: nil)
                ruler.render(self)
                updateScrollers()
            }
        }
        let x = CGFloat(scale.x(ofFrame: frame))
        clipArea.placePlayhead(x: x, colors: colors)
        ruler.placePlayhead(x: x, colors: colors)
        if frame != lastPlayhead {
            lastPlayhead = frame
            corner.needsDisplay = true
        }
    }

    // MARK: Helpers

    /// A clip-area point in content coordinates (y scrolled).
    func contentPoint(_ point: NSPoint) -> CGPoint { CGPoint(x: point.x, y: point.y + scrollY) }

    static func symbolImage(_ name: String, pointSize: CGFloat, color: NSColor) -> CGImage? {
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: pointSize, weight: .semibold)) else { return nil }
        let size = symbol.size
        let image = NSImage(size: size, flipped: false) { rect in
            symbol.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        var rect = CGRect(origin: .zero, size: size)
        return image.cgImage(forProposedRect: &rect, context: nil, hints: [.ctm: AffineTransform(scale: 2)])
    }

    /// Diagonal stripes for offline clips, as Resolve marks missing media.
    static func stripes(_ color: NSColor) -> CGColor {
        let size = NSSize(width: 12, height: 12)
        let image = NSImage(size: size, flipped: false) { rect in
            color.setFill()
            rect.fill()
            color.blended(withFraction: 0.35, of: .black)!.setFill()
            let path = NSBezierPath()
            for offset in stride(from: -12.0, through: 12, by: 12) {
                path.move(to: NSPoint(x: offset, y: 0))
                path.line(to: NSPoint(x: offset + 6, y: 0))
                path.line(to: NSPoint(x: offset + 18, y: 12))
                path.line(to: NSPoint(x: offset + 12, y: 12))
                path.close()
            }
            path.fill()
            return true
        }
        return NSColor(patternImage: image).cgColor
    }
}

/// What a flush animates: clips (and transitions) added and removed by an outside change.
struct ChangeAnimation {
    var added: Set<String>
    var removed: Set<String>
    static let duration: CFTimeInterval = 0.22
}

/// A preview of something being dropped, in content coordinates.
struct TimelineGhost: Equatable {
    var rect: CGRect
    var kind: TrackKind
    var name: String
    var valid: Bool
}
