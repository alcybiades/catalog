import AppKit
import SceneKit

/// A 3D model tab's page (and the assistant lightbox's): the model in an
/// interactive SceneKit viewport on a studio set, with a small control
/// cluster (frame, wireframe, grid, auto-rotate, up axis, play). It loads
/// off the main thread with a spinner for slow files, converts Blender
/// files through Blender, says so when a file can't be shown, reloads
/// when the file (or its materials and textures) change on disk, and stops
/// rendering when hidden.
final class ModelPane: NSView, ThemeRefreshing {
    enum Chrome { case tab, lightbox }
    enum State: Equatable {
        case idle, loading, converting, ready
        case failed(String)
        /// A Blender file with no Blender to convert it.
        case needsBlender
    }

    let sceneView = ModelSceneView()
    let chrome: Chrome
    private(set) var url: URL?
    private(set) var state: State = .idle
    private(set) var stage: ModelStage?
    /// Called when the model (and so the status line) changes.
    var onChange: (() -> Void)?

    private let controls = NSGlassEffectView()
    private var frameButton: NSButton!
    private var wireButton: NSButton!
    private var gridButton: NSButton!
    private var rotateButton: NSButton!
    private var axisButton: NSButton!
    private var playButton: NSButton!
    private let icon = NSImageView()
    private let message = NSTextField(wrappingLabelWithString: "")
    private let openButton = NSButton(title: "Open in Default App", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private let messageStack: NSStackView
    private var generation = 0
    private var watchers: [FileWatcher] = []
    private var blenderJob: BlenderConverter.Job?
    private var progressTimer: Timer?
    private var spinnerDelay: DispatchWorkItem?
    private var paused = false
    /// The converted USDZ behind a Blender file.
    private var sourceZUp: Bool?

    /// The view's options, shared by every model this session. Test runs
    /// may start with `--model-wireframe`, `--model-no-grid` or
    /// `--model-rotate`.
    private static var showsGrid = !testFlag("--model-no-grid")
    private static var wireframe = testFlag("--model-wireframe")
    private static var autoRotate = testFlag("--model-rotate")
    private static func testFlag(_ flag: String) -> Bool { AppState.isTesting && CommandLine.arguments.contains(flag) }
    /// Per file: an up-axis flip, and where the camera was left (so
    /// switching tabs or windows, and reloads, keep the view).
    private static var flipped: [String: Bool] = [:]
    private static var cameras: [String: ModelFraming.Orbit] = [:]

    init(chrome: Chrome = .tab) {
        self.chrome = chrome
        messageStack = NSStackView(views: [icon, spinner, message, openButton])
        super.init(frame: .zero)
        wantsLayer = true
        sceneView.antialiasingMode = .multisampling4X
        sceneView.rendersContinuously = false
        sceneView.isPlaying = false
        sceneView.allowsCameraControl = false
        sceneView.autoenablesDefaultLighting = false
        sceneView.isHidden = true
        sceneView.onOrbit = { [weak self] orbit in self?.remember(orbit) }
        sceneView.onFrame = { [weak self] in self?.frameModel(animated: true) }
        sceneView.menuProvider = { [weak self] in
            guard let url = self?.url else { return [] }
            return ImageClipboard.menuItems(for: url)
        }

        frameButton = button("viewfinder", "Frame the Model (double-click)", #selector(frameAction))
        wireButton = button("cube.transparent", "Wireframe", #selector(toggleWireframe))
        gridButton = button("square.grid.3x3", "Grid", #selector(toggleGrid))
        rotateButton = button("rotate.3d", "Auto-Rotate", #selector(toggleRotate))
        axisButton = NSButton(title: "Y↑", target: self, action: #selector(toggleAxis))
        axisButton.isBordered = false
        axisButton.font = .systemFont(ofSize: 12, weight: .semibold)
        axisButton.widthAnchor.constraint(equalToConstant: 30).isActive = true
        playButton = button("pause.fill", "Pause the Animation", #selector(togglePlay))
        playButton.isHidden = true
        let row = NSStackView(views: [frameButton, wireButton, gridButton, rotateButton, axisButton, playButton])
        row.spacing = 4
        row.edgeInsets = NSEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
        controls.contentView = row
        controls.cornerRadius = 17
        controls.isHidden = true

        icon.symbolConfiguration = .init(pointSize: 30, weight: .light)
        message.alignment = .center
        message.maximumNumberOfLines = 4
        spinner.style = .spinning
        spinner.controlSize = .regular
        spinner.isDisplayedWhenStopped = false
        openButton.target = self
        openButton.action = #selector(openInDefaultApp)
        openButton.bezelStyle = .push
        messageStack.orientation = .vertical
        messageStack.alignment = .centerX
        messageStack.spacing = 12
        messageStack.isHidden = true

        [sceneView, messageStack, controls].forEach(addSubview)
        applyTheme()
        updateButtons()
    }
    required init?(coder: NSCoder) { fatalError() }

    private func button(_ symbol: String, _ label: String, _ action: Selector) -> NSButton {
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
            ?? NSImage(systemSymbolName: "circle", accessibilityDescription: label)!
        let button = NSButton(image: image, target: self, action: action)
        button.isBordered = false
        button.toolTip = label
        button.symbolConfiguration = .init(pointSize: 13, weight: .medium)
        button.widthAnchor.constraint(equalToConstant: 26).isActive = true
        button.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return button
    }

    func applyTheme() {
        let dark = chrome == .lightbox || Theme.palette.isDark
        appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        message.font = Theme.interfaceFont(size: 14)
        message.textColor = chrome == .lightbox ? NSColor(white: 1, alpha: 0.85) : Theme.secondary
        icon.contentTintColor = message.textColor
        applyBackdrop()
        updateButtons()
    }

    /// The set's backdrop follows the theme: its background, lifted a
    /// little in the middle, with the grid in its wash colour.
    private func applyBackdrop() {
        guard let stage else { return }
        let center: NSColor, edge: NSColor, grid: NSColor
        if chrome == .lightbox {
            center = NSColor(white: 0.24, alpha: 1)
            edge = NSColor(white: 0.12, alpha: 1)
            grid = NSColor(white: 1, alpha: 0.16)
        } else {
            let base = (Theme.background.usingColorSpace(.sRGB) ?? .windowBackgroundColor).withAlphaComponent(1)
            let dark = Theme.palette.isDark
            center = base.blended(withFraction: dark ? 0.09 : 0.55, of: .white) ?? base
            edge = base.blended(withFraction: dark ? 0.12 : 0.05, of: .black) ?? base
            grid = (Theme.wash.usingColorSpace(.sRGB) ?? .gray).withAlphaComponent(dark ? 0.18 : 0.24)
        }
        stage.scene.background.contents = ModelStage.backdrop(center: center, edge: edge)
        stage.gridColor = grid
    }

    override func layout() {
        super.layout()
        sceneView.frame = bounds
        let fitting = messageStack.fittingSize
        let width = min(max(fitting.width, 320), bounds.width - 40)
        message.preferredMaxLayoutWidth = width
        let height = messageStack.fittingSize.height
        messageStack.frame = NSRect(x: ((bounds.width - width) / 2).rounded(), y: ((bounds.height - height) / 2).rounded(),
                                    width: width, height: height)
        // At the top of a tab (its bottom corners hold the page actions and
        // the status line); at the bottom of the lightbox, under its buttons.
        let size = controls.fittingSize
        let fromTop = chrome == .tab
        let margin: CGFloat = 14
        let y = fromTop != isFlipped ? bounds.height - size.height - margin : margin
        controls.frame = NSRect(x: ((bounds.width - size.width) / 2).rounded(), y: y, width: size.width, height: size.height)
    }

    // MARK: Loading

    /// Shows the model at `url`, read off the main thread.
    func show(_ url: URL) {
        suspend()
        self.url = url
        generation += 1
        if ModelFormat(url: url) == .blend { convert(url) } else { load(url, from: url, format: nil) }
    }

    /// Lets go of the model and stops rendering; cancels a conversion.
    func suspend() {
        generation += 1
        blenderJob?.cancel(); blenderJob = nil
        progressTimer?.invalidate(); progressTimer = nil
        spinnerDelay?.cancel(); spinnerDelay = nil
        watchers = []
        sceneView.isPlaying = false
        sceneView.scene = nil
        sceneView.stage = nil
        sceneView.isHidden = true
        stage = nil
        url = nil
        sourceZUp = nil
        state = .idle
        controls.isHidden = true
        messageStack.isHidden = true
        spinner.stopAnimation(nil)
    }

    private func load(_ url: URL, from source: URL, format: ModelFormat?, zUp: Bool? = nil) {
        let token = generation
        if stage == nil {
            state = .loading
            // A spinner only for files slow enough to notice.
            let delay = DispatchWorkItem { [weak self] in
                guard let self, self.generation == token, self.state == .loading else { return }
                self.showProgress("Loading “\(url.lastPathComponent)”…")
            }
            spinnerDelay = delay
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: delay)
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try ModelLoader.load(source, as: format) }
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.spinnerDelay?.cancel()
                switch result {
                case .success(let model): self.present(model, url: url, zUp: zUp)
                case .failure(let error): self.fail((error as? ModelError)?.message ?? error.localizedDescription, url: url)
                }
                self.watch(url, dependencies: (try? result.get())?.dependencies ?? [])
            }
        }
    }

    private func convert(_ url: URL) {
        state = .converting
        let token = generation
        let job = BlenderConverter.convert(url) { [weak self] result in
            guard let self, self.generation == token else { return }
            self.blenderJob = nil
            self.progressTimer?.invalidate(); self.progressTimer = nil
            switch result {
            case .success(let converted):
                self.sourceZUp = converted.zUp
                self.load(url, from: converted.url, format: .usd, zUp: converted.zUp)
            case .failure(.notInstalled):
                self.state = .needsBlender
                self.showMessage(BlenderConverter.Failure.notInstalled.message, symbol: "cube.transparent", offerOpen: true)
                self.watch(url, dependencies: [])
                self.onChange?()
            case .failure(let failure):
                self.fail(failure.message, url: url)
                self.watch(url, dependencies: [])
            }
        }
        guard let job else { return }
        blenderJob = job
        showProgress("Converting “\(url.lastPathComponent)” with Blender…")
        progressTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self, weak job] _ in
            guard let self, let job else { return }
            let seconds = Int(Date().timeIntervalSince(job.started))
            self.message.stringValue = "Converting “\(url.lastPathComponent)” with Blender… \(seconds)s"
        }
    }

    private func watch(_ url: URL, dependencies: [URL]) {
        guard watchers.isEmpty else { return }
        watchers = ([url] + dependencies).map { file in FileWatcher(url: file) { [weak self] in self?.reload() } }
    }

    /// The file (or a material or texture) changed: read it again,
    /// keeping the camera.
    private func reload() {
        guard let url, state != .converting else { return }
        generation += 1
        watchers = []
        if ModelFormat(url: url) == .blend { convert(url) } else { load(url, from: url, format: nil) }
    }

    private func present(_ model: LoadedModel, url: URL, zUp: Bool?) {
        let key = url.standardizedFileURL.path
        let base = zUp ?? model.format.isZUpByDefault
        let stage = ModelStage(model: model, style: .viewer, zUp: Self.flipped[key] == true ? !base : base)
        self.stage = stage
        applyBackdrop()
        stage.gridVisible = Self.showsGrid
        stage.setWireframe(Self.wireframe)
        stage.scene.isPaused = paused
        sceneView.stage = stage
        sceneView.scene = stage.scene
        sceneView.pointOfView = stage.cameraNode
        if let orbit = Self.cameras[key] { sceneView.orbit = orbit } else { frameModel(animated: false) }
        applyRotation()
        sceneView.isHidden = false
        messageStack.isHidden = true
        spinner.stopAnimation(nil)
        controls.isHidden = false
        state = .ready
        playButton.isHidden = !model.hasAnimation
        updatePlaying()
        updateButtons()
        needsLayout = true
        onChange?()
    }

    private func fail(_ text: String, url: URL) {
        stage = nil
        sceneView.stage = nil
        sceneView.scene = nil
        sceneView.isHidden = true
        controls.isHidden = true
        state = .failed(text)
        showMessage(text, symbol: "exclamationmark.triangle", offerOpen: true)
        onChange?()
    }

    private func showMessage(_ text: String, symbol: String, offerOpen: Bool) {
        spinner.stopAnimation(nil)
        spinner.isHidden = true
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.isHidden = false
        message.stringValue = text
        openButton.isHidden = !offerOpen
        messageStack.isHidden = false
        needsLayout = true
    }

    private func showProgress(_ text: String) {
        icon.isHidden = true
        spinner.isHidden = false
        spinner.startAnimation(nil)
        message.stringValue = text
        openButton.isHidden = true
        messageStack.isHidden = false
        needsLayout = true
    }

    @objc private func openInDefaultApp() {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }

    // MARK: Status

    /// The status line: the name, the counts, the size and the file's size.
    func status(name: String) -> String {
        var parts = [name]
        if let stage {
            let numbers = NumberFormatter()
            numbers.numberStyle = .decimal
            func count(_ value: Int, _ noun: String) -> String {
                (numbers.string(from: NSNumber(value: value)) ?? "\(value)") + " " + noun + (value == 1 ? "" : "s")
            }
            parts.append(count(stage.model.vertexCount, "vertex").replacingOccurrences(of: "vertexs", with: "vertices"))
            parts.append(count(stage.model.triangleCount, "triangle"))
            parts.append(Self.dimensions(stage.size))
        } else if state == .converting {
            parts.append("converting with Blender")
        }
        if let url, let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber {
            parts.append(ByteCountFormatter.string(fromByteCount: size.int64Value, countStyle: .file))
        }
        return parts.joined(separator: " · ")
    }

    /// "2.76 × 0.76 × 2.76": width, height, depth, three significant digits.
    static func dimensions(_ size: SIMD3<Float>) -> String {
        let formatter = NumberFormatter()
        formatter.usesSignificantDigits = true
        formatter.maximumSignificantDigits = 3
        formatter.minimumSignificantDigits = 1
        return [size.x, size.y, size.z].map { formatter.string(from: NSNumber(value: $0)) ?? "\($0)" }.joined(separator: " × ")
    }

    // MARK: Controls

    private func remember(_ orbit: ModelFraming.Orbit) {
        guard let url else { return }
        Self.cameras[url.standardizedFileURL.path] = orbit
    }

    func frameModel(animated: Bool) {
        guard let stage else { return }
        let aspect = sceneView.bounds.height > 0 ? Float(sceneView.bounds.width / sceneView.bounds.height) : 1.5
        sceneView.setOrbit(stage.framing(aspect: aspect, margin: 1.25), animated: animated)
    }

    @objc private func frameAction() { frameModel(animated: true) }

    @objc private func toggleWireframe() {
        Self.wireframe.toggle()
        stage?.setWireframe(Self.wireframe)
        updateButtons()
    }

    @objc private func toggleGrid() {
        Self.showsGrid.toggle()
        stage?.gridVisible = Self.showsGrid
        updateButtons()
    }

    @objc private func toggleRotate() {
        Self.autoRotate.toggle()
        applyRotation()
        updatePlaying()
        updateButtons()
    }

    @objc private func toggleAxis() {
        guard let url, let stage else { return }
        let key = url.standardizedFileURL.path
        Self.flipped[key] = !(Self.flipped[key] ?? false)
        stage.setZUp(!stage.zUp)
        applyBackdrop()
        stage.gridVisible = Self.showsGrid
        frameModel(animated: true)
        updateButtons()
        onChange?()
    }

    @objc private func togglePlay() {
        paused.toggle()
        stage?.scene.isPaused = paused
        updatePlaying()
        updateButtons()
    }

    private func applyRotation() {
        guard let stage else { return }
        stage.turntable.removeAction(forKey: "turntable")
        if Self.autoRotate {
            stage.turntable.runAction(.repeatForever(.rotateBy(x: 0, y: .pi * 2, z: 0, duration: 16)), forKey: "turntable")
        }
    }

    /// Renders continuously only while something moves.
    private func updatePlaying() {
        guard let stage else { sceneView.isPlaying = false; return }
        sceneView.isPlaying = Self.autoRotate || (stage.model.hasAnimation && !paused)
    }

    private func updateButtons() {
        let on = NSColor.controlAccentColor, off = chrome == .lightbox ? NSColor(white: 1, alpha: 0.85) : NSColor.labelColor
        wireButton?.contentTintColor = Self.wireframe ? on : off
        gridButton?.contentTintColor = Self.showsGrid ? on : off
        rotateButton?.contentTintColor = Self.autoRotate ? on : off
        frameButton?.contentTintColor = off
        playButton?.contentTintColor = off
        playButton?.image = NSImage(systemSymbolName: paused ? "play.fill" : "pause.fill", accessibilityDescription: nil)
        playButton?.toolTip = paused ? "Play the Animation" : "Pause the Animation"
        let zUp = stage?.zUp ?? false
        axisButton?.title = zUp ? "Z↑" : "Y↑"
        axisButton?.contentTintColor = off
        axisButton?.attributedTitle = NSAttributedString(string: zUp ? "Z↑" : "Y↑", attributes: [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: off,
        ])
        axisButton?.toolTip = zUp ? "Treated as Z-up: click to treat it as Y-up" : "Treated as Y-up: click to treat it as Z-up"
    }
}

/// The viewport: SceneKit's view with Catalog's camera. Drag orbits;
/// two-finger scroll, right-drag or Option-drag pans; pinch or a mouse
/// wheel zooms; double-click frames the model.
final class ModelSceneView: SCNView {
    weak var stage: ModelStage?
    var onOrbit: ((ModelFraming.Orbit) -> Void)?
    var onFrame: (() -> Void)?
    var menuProvider: (() -> [NSMenuItem])?
    var orbit = ModelFraming.Orbit(target: .zero, yaw: ModelFraming.defaultYaw, pitch: ModelFraming.defaultPitch, distance: 5) {
        didSet { stage?.apply(orbit); onOrbit?(orbit) }
    }
    private var rightDragged = false

    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func setOrbit(_ target: ModelFraming.Orbit, animated: Bool) {
        guard animated, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { orbit = target; return }
        SCNTransaction.begin()
        SCNTransaction.animationDuration = 0.35
        SCNTransaction.animationTimingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        orbit = target
        SCNTransaction.commit()
    }

    private var radius: Float { max(stage?.radius ?? 1, 1e-6) }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        if event.modifierFlags.contains(.control) { showMenu(event); return }
        if event.clickCount == 2 { onFrame?() }
    }

    override func mouseDragged(with event: NSEvent) {
        if event.modifierFlags.contains(.option) || event.modifierFlags.contains(.shift) { pan(dx: event.deltaX, dy: event.deltaY); return }
        var next = orbit
        next.yaw -= Float(event.deltaX) * 0.008
        next.pitch = min(max(next.pitch + Float(event.deltaY) * 0.008, -1.55), 1.55)
        orbit = next
    }

    override func rightMouseDown(with event: NSEvent) { rightDragged = false }
    override func rightMouseDragged(with event: NSEvent) {
        rightDragged = true
        pan(dx: event.deltaX, dy: event.deltaY)
    }
    override func rightMouseUp(with event: NSEvent) {
        if !rightDragged { showMenu(event) }
    }
    override func otherMouseDragged(with event: NSEvent) { pan(dx: event.deltaX, dy: event.deltaY) }

    /// Trackpads pan (with ⌘, zoom); a mouse wheel zooms.
    override func scrollWheel(with event: NSEvent) {
        if event.hasPreciseScrollingDeltas, !event.modifierFlags.contains(.command) {
            pan(dx: -event.scrollingDeltaX, dy: -event.scrollingDeltaY)
        } else {
            let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY * 0.01 : event.scrollingDeltaY * 0.1
            zoom(by: Float(1 - max(min(delta, 0.5), -0.5)))
        }
    }

    override func magnify(with event: NSEvent) {
        zoom(by: Float(1 / max(0.2, 1 + event.magnification)))
    }

    private func zoom(by factor: Float) {
        var next = orbit
        next.distance = min(max(next.distance * factor, radius * 0.05), radius * 60)
        orbit = next
    }

    /// Moves the target across the view, at the speed the model moves.
    private func pan(dx: CGFloat, dy: CGFloat) {
        guard bounds.height > 0 else { return }
        var next = orbit
        let back = next.direction
        let right = simd_normalize(simd_cross(SIMD3<Float>(0, 1, 0), back))
        let up = simd_cross(back, right)
        let perPoint = 2 * next.distance * tan(ModelFraming.fieldOfView * .pi / 360) / Float(bounds.height)
        next.target += (-right * Float(dx) + up * Float(dy)) * perPoint
        orbit = next
    }

    private func showMenu(_ event: NSEvent) {
        let items = menuProvider?() ?? []
        guard !items.isEmpty else { return }
        let menu = NSMenu()
        items.forEach(menu.addItem)
        NSMenu.popUpContextMenu(menu, with: event, for: self)
    }

    override func menu(for event: NSEvent) -> NSMenu? { nil }

    override func keyDown(with event: NSEvent) {
        switch event.charactersIgnoringModifiers {
        case "f", "0": onFrame?()
        default: super.keyDown(with: event)
        }
    }

    /// Scripted snapshots: covers each visible 3D view in `window` with a
    /// still rendered offscreen (the window server has no frame for a view
    /// SceneKit isn't drawing); the returned closure removes them.
    static func showStills(in window: NSWindow) -> () -> Void {
        func views(in view: NSView) -> [ModelSceneView] {
            (view as? ModelSceneView).map { [$0] } ?? view.subviews.flatMap(views)
        }
        guard let content = window.contentView else { return {} }
        var stills: [NSView] = []
        for view in views(in: content) where view.scene != nil && !view.isHiddenOrHasHiddenAncestor && view.bounds.width > 0 {
            let still = NSImageView(frame: view.bounds)
            still.image = view.snapshot()
            still.imageScaling = .scaleAxesIndependently
            view.addSubview(still)
            stills.append(still)
        }
        guard !stills.isEmpty else { return {} }
        window.displayIfNeeded()
        CATransaction.flush()
        return { stills.forEach { $0.removeFromSuperview() } }
    }
}
