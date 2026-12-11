import AppKit

/// The viewer's controls: go to start, step back, play/pause, step
/// forward, go to end, loop; the playhead's timecode (click to type one)
/// and the duration; the crop toggle, zoom and full screen.
final class ViewerTransportBar: NSView, NSTextFieldDelegate {
    let session: EditorSession
    let engine: PlaybackEngine
    var onZoom: ((ViewerZoom) -> Void)?
    var onFullScreen: (() -> Void)?
    var onCropMode: ((Bool) -> Void)?
    var zoom = ViewerZoom.fit { didSet { zoomButton.title = zoom.title } }
    var isFullScreen = false { didSet { updateFullScreenButton(); applyTheme() } }

    private let startButton = NSButton()
    private let backButton = NSButton()
    private let playButton = NSButton()
    private let forwardButton = NSButton()
    private let endButton = NSButton()
    private let loopButton = NSButton()
    let timecode = TimecodeField()
    private let durationLabel = NSTextField(labelWithString: "")
    private let rateLabel = NSTextField(labelWithString: "")
    private let cropButton = NSButton()
    private let zoomButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let fullScreenButton = NSButton()
    private let background = NSView()
    private var row: NSStackView!

    init(session: EditorSession, engine: PlaybackEngine) {
        self.session = session
        self.engine = engine
        super.init(frame: .zero)
        wantsLayer = true
        configure(startButton, "backward.end.fill", "Go to Start (Home)", #selector(goToStart))
        configure(backButton, "backward.frame.fill", "Step Back (←)", #selector(stepBack))
        configure(playButton, "play.fill", "Play (Space)", #selector(togglePlay))
        configure(forwardButton, "forward.frame.fill", "Step Forward (→)", #selector(stepForward))
        configure(endButton, "forward.end.fill", "Go to End (End)", #selector(goToEnd))
        configure(loopButton, "repeat", "Loop", #selector(toggleLoop))
        configure(cropButton, "crop", "Crop Handles", #selector(toggleCrop))
        configure(fullScreenButton, "arrow.up.left.and.arrow.down.right", "Full Screen (F)", #selector(fullScreen))
        playButton.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        cropButton.setButtonType(.pushOnPushOff)

        timecode.font = .monospacedDigitSystemFont(ofSize: 13, weight: .medium)
        timecode.delegate = self
        timecode.onCommit = { [weak self] text in self?.commitTimecode(text) }
        timecode.onCancel = { [weak self] in
            guard let self else { return }
            self.timecode.stringValue = Timecode.string(self.session.playhead, fps: self.session.project.settings.fps)
        }
        timecode.toolTip = "Playhead timecode: click to type a time"
        durationLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        durationLabel.toolTip = "Timeline duration"
        rateLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        rateLabel.isHidden = true
        for label in [durationLabel, rateLabel] {
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }

        zoomButton.isBordered = false
        zoomButton.font = .systemFont(ofSize: 11.5, weight: .medium)
        zoomButton.menu?.addItem(NSMenuItem(title: "Fit", action: nil, keyEquivalent: ""))
        for zoom in ViewerZoom.allCases {
            let item = NSMenuItem(title: zoom.title, action: #selector(zoomChosen(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = zoom.rawValue
            zoomButton.menu?.addItem(item)
        }
        zoomButton.title = "Fit"
        zoomButton.toolTip = "Viewer zoom"
        (zoomButton.cell as? NSPopUpButtonCell)?.arrowPosition = .arrowAtBottom
        zoomButton.refusesFirstResponder = true

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let separator = NSTextField(labelWithString: "/")
        separator.font = .systemFont(ofSize: 11.5)
        separator.textColor = .tertiaryLabelColor
        row = NSStackView(views: [startButton, backButton, playButton, forwardButton, endButton, loopButton,
                                  timecode, separator, durationLabel, rateLabel, spacer, cropButton, zoomButton, fullScreenButton])
        row.spacing = 6
        row.setCustomSpacing(14, after: loopButton)
        row.setCustomSpacing(4, after: timecode)
        row.setCustomSpacing(4, after: separator)
        row.setCustomSpacing(10, after: durationLabel)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 10)
        row.translatesAutoresizingMaskIntoConstraints = false
        background.wantsLayer = true
        background.translatesAutoresizingMaskIntoConstraints = false
        addSubview(background)
        addSubview(row)
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor), background.trailingAnchor.constraint(equalTo: trailingAnchor),
            background.topAnchor.constraint(equalTo: topAnchor), background.bottomAnchor.constraint(equalTo: bottomAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor), row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
            timecode.widthAnchor.constraint(equalToConstant: 96),
        ])
        engine.onStateChange = { [weak self] in self?.refresh() }
        applyTheme()
        refresh()
    }
    required init?(coder: NSCoder) { fatalError() }

    override var mouseDownCanMoveWindow: Bool { false }

    private func configure(_ button: NSButton, _ symbol: String, _ label: String, _ action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.isBordered = false
        button.toolTip = label
        button.target = self
        button.action = action
        button.symbolConfiguration = .init(pointSize: 12.5, weight: .semibold)
        button.imageScaling = .scaleNone
        button.refusesFirstResponder = true
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
    }

    func applyTheme() {
        let foreground = isFullScreen ? NSColor.white : Theme.foreground
        appearance = NSAppearance(named: isFullScreen || Theme.palette.isDark ? .darkAqua : .aqua)
        for button in [startButton, backButton, playButton, forwardButton, endButton, fullScreenButton] {
            button.contentTintColor = foreground
        }
        timecode.textColor = foreground
        durationLabel.textColor = foreground.withAlphaComponent(0.55)
        rateLabel.textColor = foreground
        zoomButton.contentTintColor = foreground.withAlphaComponent(0.8)
        background.layer?.backgroundColor = isFullScreen ? NSColor.black.withAlphaComponent(0.6).cgColor : NSColor.clear.cgColor
        background.layer?.cornerRadius = isFullScreen ? 12 : 0
        updateLoopButton()
        updateCropButton()
    }

    func refresh() {
        let fps = session.project.settings.fps
        if !timecode.isEditing { timecode.stringValue = Timecode.string(session.playhead, fps: fps) }
        durationLabel.stringValue = Timecode.string(session.project.duration, fps: fps)
        let playing = engine.isPlaying
        playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: playing ? "Pause" : "Play")
        playButton.toolTip = playing ? "Pause (Space)" : "Play (Space)"
        let rate = engine.rate
        let shuttling = rate != 0 && rate != 1
        rateLabel.isHidden = !shuttling
        if shuttling { rateLabel.stringValue = (rate < 0 ? "◀︎ " : "") + "\(Int(abs(rate)))×" }
        updateLoopButton()
    }

    private func updateLoopButton() {
        let foreground = isFullScreen ? NSColor.white : Theme.foreground
        loopButton.contentTintColor = engine.loops ? NSColor.controlAccentColor : foreground.withAlphaComponent(0.45)
        loopButton.toolTip = engine.loops ? "Loop: On" : "Loop: Off"
    }

    private func updateCropButton() {
        let foreground = isFullScreen ? NSColor.white : Theme.foreground
        cropButton.contentTintColor = cropButton.state == .on ? NSColor.controlAccentColor : foreground.withAlphaComponent(0.7)
        cropButton.toolTip = cropButton.state == .on ? "Crop handles: On (edges crop the selected clip)" : "Crop handles: Off (drag to move, corners to scale)"
        cropButton.isHidden = isFullScreen
    }

    private func updateFullScreenButton() {
        let symbol = isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        fullScreenButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        fullScreenButton.toolTip = isFullScreen ? "Exit Full Screen (Esc)" : "Full Screen (F)"
        zoomButton.isHidden = isFullScreen
    }

    var isCropMode: Bool {
        get { cropButton.state == .on }
        set { cropButton.state = newValue ? .on : .off; updateCropButton(); onCropMode?(newValue) }
    }

    // MARK: Actions

    @objc private func goToStart() { engine.pause(); engine.seek(toFrame: 0) }
    @objc private func goToEnd() { engine.pause(); engine.seek(toFrame: session.project.duration) }
    @objc private func stepBack() { engine.step(frames: -1) }
    @objc private func stepForward() { engine.step(frames: 1) }
    @objc private func togglePlay() { engine.togglePlay() }
    @objc private func toggleLoop() { engine.loops.toggle(); updateLoopButton() }
    @objc private func fullScreen() { onFullScreen?() }
    @objc private func toggleCrop() { updateCropButton(); onCropMode?(cropButton.state == .on) }

    @objc private func zoomChosen(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let zoom = ViewerZoom(rawValue: raw) else { return }
        self.zoom = zoom
        onZoom?(zoom)
    }

    private func commitTimecode(_ text: String) {
        let fps = session.project.settings.fps
        if let frame = Timecode.frame(from: text, fps: fps, relativeTo: session.playhead) {
            engine.pause()
            engine.seek(toFrame: frame)
        } else {
            NSSound.beep()
        }
        timecode.stringValue = Timecode.string(session.playhead, fps: fps)
        window?.makeFirstResponder(superview)
    }
}

/// The playhead's timecode: reads like a label, edits on click. Return
/// jumps there; Esc puts the time back.
final class TimecodeField: NSTextField {
    var onCommit: ((String) -> Void)?
    var onCancel: (() -> Void)?
    private(set) var isEditing = false

    init() {
        super.init(frame: .zero)
        isBordered = false
        drawsBackground = false
        isEditable = true
        isSelectable = true
        focusRingType = .none
        alignment = .left
        lineBreakMode = .byClipping
        cell?.isScrollable = true
        setContentHuggingPriority(.required, for: .horizontal)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became {
            isEditing = true
            currentEditor()?.selectAll(nil)
        }
        return became
    }

    override func textDidEndEditing(_ notification: Notification) {
        let movement = (notification.userInfo?["NSTextMovement"] as? Int).flatMap(NSTextMovement.init(rawValue:))
        isEditing = false
        super.textDidEndEditing(notification)
        if movement == .return { onCommit?(stringValue) } else { onCancel?() }
    }

    override func cancelOperation(_ sender: Any?) {
        isEditing = false
        abortEditing()
        onCancel?()
    }
}
