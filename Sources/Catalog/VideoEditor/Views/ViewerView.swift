import AppKit
import AVFoundation

/// How large the viewer shows the frame.
enum ViewerZoom: String, CaseIterable {
    case fit, half, actual, double

    var title: String {
        switch self {
        case .fit: "Fit"
        case .half: "50%"
        case .actual: "100%"
        case .double: "200%"
        }
    }

    /// Image pixels per screen pixel; nil to fit.
    var factor: CGFloat? {
        switch self {
        case .fit: nil
        case .half: 0.5
        case .actual: 1
        case .double: 2
        }
    }
}

/// The program monitor: the playback engine's picture, aspect-fit (or
/// zoomed) on a surround, the crop and transform handles, and a transport
/// bar. F (or the button) shows it alone, full screen, with the transport
/// on hover; Esc comes back. Keys: Space, J/K/L, ←/→ (⇧ for a second),
/// ↑/↓ (cuts), Home/End, F.
final class ViewerView: NSView, ThemeRefreshing {
    let session: EditorSession
    let engine: PlaybackEngine
    let canvas = ViewerCanvas()
    let overlay: TransformOverlay
    let transport: ViewerTransportBar
    private let offlineLabel = NSTextField(labelWithString: "Media Offline")
    var zoom = ViewerZoom.fit { didSet { panOffset = .zero; transport.zoom = zoom; needsLayout = true } }
    private var panOffset = CGPoint.zero
    private(set) var fullScreen: ViewerFullScreen?
    /// Asked to put the viewer back after full screen.
    var onExitFullScreen: (() -> Void)?

    init(session: EditorSession, engine: PlaybackEngine) {
        self.session = session
        self.engine = engine
        overlay = TransformOverlay(session: session)
        transport = ViewerTransportBar(session: session, engine: engine)
        super.init(frame: .zero)
        wantsLayer = true
        canvas.videoLayer = engine.layer
        addSubview(canvas)
        addSubview(overlay)
        addSubview(offlineLabel)
        addSubview(transport)
        offlineLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        offlineLabel.textColor = NSColor(calibratedRed: 1, green: 0.45, blue: 0.42, alpha: 1)
        offlineLabel.isHidden = true
        transport.onZoom = { [weak self] zoom in self?.zoom = zoom }
        transport.onFullScreen = { [weak self] in self?.toggleFullScreen() }
        transport.onCropMode = { [weak self] on in self?.overlay.cropMode = on }
        applyTheme()
        observe()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var acceptsFirstResponder: Bool { true }
    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { engine.attach(to: canvas) }
    }

    func applyTheme() {
        canvas.surround = fullScreen != nil ? .black
            : Theme.palette.isDark ? NSColor.black.withAlphaComponent(0.32) : NSColor.black.withAlphaComponent(0.07)
        transport.applyTheme()
    }

    // MARK: Observation

    private func observe() {
        withObservationTracking {
            _ = session.playhead
            _ = session.project
            _ = session.selection
            _ = session.offlineMedia
        } onChange: { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.window != nil || self.fullScreen != nil else { return }
                    self.refresh()
                    self.observe()
                }
            }
        }
        refresh()
    }

    private var lastRenderSize = CGSize.zero

    func refresh() {
        transport.refresh()
        overlay.refresh()
        let size = session.project.settings.renderSize
        if size != lastRenderSize { lastRenderSize = size; needsLayout = true }
        offlineLabel.isHidden = !isOfflineUnderPlayhead
    }

    /// The top visible clip under the playhead has no media.
    private var isOfflineUnderPlayhead: Bool {
        let project = session.project
        for track in project.videoTracks.reversed() where !track.hidden {
            guard let index = track.clipIndex(at: session.playhead) else { continue }
            let clip = track.clips[index]
            guard clip.enabled else { continue }
            return session.offlineMedia[clip.mediaID] != nil
        }
        return false
    }

    // MARK: Layout

    static let transportHeight: CGFloat = 40

    override func layout() {
        super.layout()
        let barHeight = Self.transportHeight
        let pictureArea: NSRect
        if let fullScreen {
            pictureArea = bounds
            let width = min(760, bounds.width - 80)
            transport.frame = NSRect(x: (bounds.midX - width / 2).rounded(), y: bounds.maxY - barHeight - 28, width: width, height: barHeight)
            transport.alphaValue = fullScreen.controlsVisible ? 1 : 0
        } else {
            pictureArea = NSRect(x: 0, y: 0, width: bounds.width, height: max(0, bounds.height - barHeight))
            transport.frame = NSRect(x: 0, y: bounds.height - barHeight, width: bounds.width, height: barHeight)
            transport.alphaValue = 1
        }
        canvas.frame = pictureArea
        let inset: CGFloat = fullScreen != nil ? 0 : 10
        let area = pictureArea.insetBy(dx: inset, dy: inset)
        let size = session.project.settings.renderSize
        var picture = NSRect.zero
        if size.width > 0, size.height > 0, area.width > 0, area.height > 0 {
            let fitScale = min(area.width / size.width, area.height / size.height)
            let backing = window?.backingScaleFactor ?? 2
            let scale = zoom.factor.map { $0 / backing } ?? fitScale
            let fitted = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            // Zoomed past the area: pan, kept on the picture.
            let maxPan = CGPoint(x: max(0, (fitted.width - area.width) / 2), y: max(0, (fitted.height - area.height) / 2))
            panOffset = CGPoint(x: max(-maxPan.x, min(maxPan.x, panOffset.x)), y: max(-maxPan.y, min(maxPan.y, panOffset.y)))
            picture = NSRect(x: (area.midX - fitted.width / 2 + panOffset.x).rounded(), y: (area.midY - fitted.height / 2 + panOffset.y).rounded(),
                             width: fitted.width, height: fitted.height)
        }
        canvas.pictureRect = convert(picture, to: canvas)
        overlay.frame = pictureArea
        overlay.pictureRect = convert(picture, to: overlay)
        overlay.isHidden = fullScreen != nil
        let labelSize = offlineLabel.fittingSize
        offlineLabel.frame = NSRect(x: (picture.midX - labelSize.width / 2).rounded(), y: (picture.midY - labelSize.height / 2).rounded(),
                                    width: labelSize.width, height: labelSize.height)
    }

    override func scrollWheel(with event: NSEvent) {
        guard zoom != .fit else { super.scrollWheel(with: event); return }
        panOffset.x += event.scrollingDeltaX
        panOffset.y += event.scrollingDeltaY
        needsLayout = true
    }

    // MARK: Events

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.clickCount == 2 { toggleFullScreen() }
    }

    override func keyDown(with event: NSEvent) {
        if !TransportKeys.handle(event, session: session, engine: engine, fullScreen: { [weak self] in self?.toggleFullScreen() }) {
            super.keyDown(with: event)
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if fullScreen != nil { toggleFullScreen() } else { super.cancelOperation(sender) }
    }

    // MARK: Full screen

    /// The viewer alone, borderless on its screen. The picture layer moves
    /// with the view, so playback carries on through the change.
    @objc func toggleFullScreen() {
        if let fullScreen {
            self.fullScreen = nil
            fullScreen.close()
            onExitFullScreen?()
        } else {
            guard let screen = window?.screen ?? NSScreen.main else { return }
            let controller = ViewerFullScreen(viewer: self, screen: screen)
            fullScreen = controller
            controller.show()
        }
        transport.isFullScreen = fullScreen != nil
        applyTheme()
        needsLayout = true
        window?.makeFirstResponder(self)
    }

    func controlsVisibilityChanged() { needsLayout = true }
}

/// The transport keys, shared by the viewer and the editor window (so they
/// work wherever the focus is, short of a text field or the timeline).
@MainActor enum TransportKeys {
    static func handle(_ event: NSEvent, session: EditorSession, engine: EditorTransport, fullScreen: (() -> Void)?) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty else { return false }
        let shift = event.modifierFlags.contains(.shift)
        let fps = Timecode.nominal(session.project.settings.fps)
        switch event.keyCode {
        case 49: engine.togglePlay()
        case 123: engine.step(frames: shift ? -fps : -1)
        case 124: engine.step(frames: shift ? fps : 1)
        case 126: jumpToCut(session: session, engine: engine, forward: false)
        case 125: jumpToCut(session: session, engine: engine, forward: true)
        case 115: engine.pause(); engine.seek(toFrame: 0)
        case 119: engine.pause(); engine.seek(toFrame: session.project.duration)
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "j": engine.shuttle(direction: -1)
            case "k": engine.pause()
            case "l": engine.shuttle(direction: 1)
            case "f":
                guard let fullScreen else { return false }
                fullScreen()
            default: return false
            }
        }
        return true
    }

    static func jumpToCut(session: EditorSession, engine: EditorTransport, forward: Bool) {
        let cuts = session.project.cutPoints()
        let here = session.playhead
        let target = forward ? cuts.first { $0 > here } : cuts.last { $0 < here }
        guard let target else { return }
        engine.pause()
        engine.seek(toFrame: target)
    }
}

/// The picture's view: the engine's layer placed at `pictureRect`, on a surround.
final class ViewerCanvas: NSView {
    var videoLayer: CALayer? {
        didSet {
            oldValue?.removeFromSuperlayer()
            if let videoLayer { layer?.addSublayer(videoLayer) }
            needsLayout = true
        }
    }
    var pictureRect: CGRect = .zero { didSet { if pictureRect != oldValue { place() } } }
    var surround: NSColor = .black { didSet { layer?.backgroundColor = surround.cgColor } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layerContentsRedrawPolicy = .never
    }
    required init?(coder: NSCoder) { fatalError() }

    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        place()
    }

    private func place() {
        guard let videoLayer else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        // The view's layer isn't flipped: put the rect in its coordinates.
        videoLayer.frame = CGRect(x: pictureRect.minX, y: bounds.height - pictureRect.maxY, width: pictureRect.width, height: pictureRect.height)
        videoLayer.contentsScale = window?.backingScaleFactor ?? 2
        CATransaction.commit()
    }
}

/// The viewer's full-screen window: borderless over the screen, black,
/// the transport fading in when the pointer moves. In test mode it opens
/// behind other windows and leaves the menu bar alone.
@MainActor
final class ViewerFullScreen: NSObject, NSWindowDelegate {
    private weak var viewer: ViewerView?
    let window: NSWindow
    private var hideTimer: Timer?
    private var monitor: Any?
    private(set) var controlsVisible = true
    private var savedOptions: NSApplication.PresentationOptions = []

    init(viewer: ViewerView, screen: NSScreen) {
        self.viewer = viewer
        window = FullScreenWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        super.init()
        window.isReleasedWhenClosed = false
        window.backgroundColor = .black
        window.collectionBehavior = [.fullScreenAuxiliary, .canJoinAllSpaces]
        window.setFrame(screen.frame, display: false)
        window.delegate = self
        window.appearance = NSAppearance(named: .darkAqua)
    }

    func show() {
        guard let viewer else { return }
        viewer.removeFromSuperview()
        let content = NSView(frame: NSRect(origin: .zero, size: window.frame.size))
        content.wantsLayer = true
        content.layer?.backgroundColor = NSColor.black.cgColor
        window.contentView = content
        viewer.frame = content.bounds
        viewer.autoresizingMask = [.width, .height]
        content.addSubview(viewer)
        if AppState.isTesting {
            window.orderBack(nil)
        } else {
            savedOptions = NSApp.presentationOptions
            NSApp.presentationOptions = [.autoHideMenuBar, .autoHideDock]
            window.level = .normal
            window.makeKeyAndOrderFront(nil)
        }
        window.makeFirstResponder(viewer)
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown]) { [weak self] event in
            if event.window === self?.window { self?.showControls() }
            return event
        }
        window.acceptsMouseMovedEvents = true
        showControls()
    }

    func close() {
        hideTimer?.invalidate()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if !AppState.isTesting { NSApp.presentationOptions = savedOptions }
        viewer?.removeFromSuperview()
        viewer?.autoresizingMask = []
        window.orderOut(nil)
        window.contentView = nil
    }

    private func showControls() {
        hideTimer?.invalidate()
        if !controlsVisible {
            controlsVisible = true
            NSCursor.unhide()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                viewer?.transport.animator().alphaValue = 1
            }
        }
        hideTimer = Timer.scheduledTimer(withTimeInterval: 2.2, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideControls() }
        }
    }

    private func hideControls() {
        guard let viewer, controlsVisible else { return }
        let point = viewer.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if viewer.transport.frame.contains(point) { showControls(); return }
        controlsVisible = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            viewer.transport.animator().alphaValue = 0
        }
        NSCursor.setHiddenUntilMouseMoves(true)
    }

    func windowWillClose(_ notification: Notification) { hideTimer?.invalidate() }
}

private final class FullScreenWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// Snapshots of windows with a viewer: the picture layer's IOSurface
/// contents can be missing from a window-server capture of a window behind
/// others, so for the capture the layer shows a still of the same frame.
@MainActor enum PlaybackStills {
    static func show(in window: NSWindow) -> () -> Void {
        func viewers(in view: NSView) -> [ViewerView] {
            (view as? ViewerView).map { [$0] } ?? view.subviews.flatMap(viewers)
        }
        guard let content = window.contentView else { return {} }
        var restores: [() -> Void] = []
        for viewer in viewers(in: content) {
            let layer = viewer.engine.layer
            guard let image = viewer.engine.currentImage() else { continue }
            let previous = layer.contents
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.contents = image
            CATransaction.commit()
            restores.append {
                // Unless a newer frame arrived meanwhile.
                if (layer.contents as AnyObject?) === (image as AnyObject) { layer.contents = previous }
            }
        }
        guard !restores.isEmpty else { return {} }
        window.displayIfNeeded()
        CATransaction.flush()
        return { restores.forEach { $0() } }
    }
}
