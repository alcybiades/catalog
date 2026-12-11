import AppKit
import AVFoundation

/// What the status line says about a video or audio file, read
/// asynchronously from its asset (never on the main thread's time).
struct MediaInfo: Equatable {
    var duration: Double = 0
    var hasVideo = false
    var hasAudio = false
    /// The picture's size as shown: the track's natural size turned by its
    /// preferred transform (phone footage is often stored sideways).
    var displaySize: CGSize?
    var fps: Double?
    var videoCodec: String?
    var audioCodec: String?
    var sampleRate: Double?

    struct Unplayable: Error {}

    static func load(_ asset: AVAsset) async throws -> MediaInfo {
        let (duration, playable, tracks) = try await asset.load(.duration, .isPlayable, .tracks)
        guard playable else { throw Unplayable() }
        var info = MediaInfo()
        info.duration = duration.isNumeric ? max(0, duration.seconds) : 0
        for track in tracks {
            if track.mediaType == .video, !info.hasVideo {
                let (size, transform, rate, formats) = try await track.load(.naturalSize, .preferredTransform,
                                                                            .nominalFrameRate, .formatDescriptions)
                guard size.width > 0, size.height > 0 else { continue }
                info.hasVideo = true
                info.displaySize = displaySize(natural: size, transform: transform)
                info.fps = rate > 0 ? Double(rate) : nil
                info.videoCodec = formats.first.map { codecName(CMFormatDescriptionGetMediaSubType($0)) }
            } else if track.mediaType == .audio, !info.hasAudio {
                let formats = try await track.load(.formatDescriptions)
                info.hasAudio = true
                if let format = formats.first {
                    info.audioCodec = codecName(CMFormatDescriptionGetMediaSubType(format))
                    if let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee, stream.mSampleRate > 0 {
                        info.sampleRate = stream.mSampleRate
                    }
                }
            }
        }
        guard info.hasVideo || info.hasAudio else { throw Unplayable() }
        return info
    }

    static func displaySize(natural: CGSize, transform: CGAffineTransform) -> CGSize {
        let turned = CGRect(origin: .zero, size: natural).applying(transform)
        return CGSize(width: abs(turned.width).rounded(), height: abs(turned.height).rounded())
    }

    /// A codec's everyday name ("H.264", "ProRes 422 HQ", "AAC"), else its
    /// four-character code.
    static func codecName(_ code: FourCharCode) -> String {
        let names: [String: String] = [
            "avc1": "H.264", "avc3": "H.264", "hvc1": "HEVC", "hev1": "HEVC", "dvh1": "HEVC (Dolby Vision)",
            "av01": "AV1", "vp09": "VP9", "mp4v": "MPEG-4", "jpeg": "Motion JPEG", "mjpa": "Motion JPEG",
            "apco": "ProRes 422 Proxy", "apcs": "ProRes 422 LT", "apcn": "ProRes 422", "apch": "ProRes 422 HQ",
            "ap4h": "ProRes 4444", "ap4x": "ProRes 4444 XQ", "aprn": "ProRes RAW", "aprh": "ProRes RAW HQ",
            "mp2v": "MPEG-2", "xdvc": "XDCAM", "dvc ": "DV", "dvcp": "DV",
            "aac ": "AAC", "aach": "HE-AAC", "aacp": "HE-AAC v2", ".mp3": "MP3", ".mp1": "MPEG Audio", ".mp2": "MPEG Audio",
            "lpcm": "PCM", "alac": "Apple Lossless", "ac-3": "AC-3", "ec-3": "E-AC-3", "opus": "Opus", "flac": "FLAC",
            "ulaw": "µ-law", "alaw": "A-law", "ima4": "IMA 4:1",
        ]
        let fourCC = fourCharacterCode(code)
        return names[fourCC] ?? fourCC.trimmingCharacters(in: .whitespaces)
    }

    static func fourCharacterCode(_ code: FourCharCode) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> $0) & 0xFF) }
        guard bytes.allSatisfy({ $0 >= 32 && $0 < 127 }) else { return String(format: "0x%08X", code) }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// "29.97 fps", "30 fps".
    static func formatRate(_ fps: Double) -> String {
        abs(fps - fps.rounded()) < 0.01 ? "\(Int(fps.rounded())) fps" : String(format: "%.2f fps", fps)
    }

    /// The status line: name · duration · size · fps · codec · file size
    /// for a video; name · duration · codec · sample rate · file size for audio.
    func status(name: String, bytes: Int64?) -> String {
        var parts = [name, MediaThumbnail.format(duration)]
        if hasVideo {
            if let displaySize { parts.append("\(Int(displaySize.width))×\(Int(displaySize.height))") }
            if let fps { parts.append(Self.formatRate(fps)) }
            if let videoCodec { parts.append(videoCodec) }
        } else {
            if let audioCodec { parts.append(audioCodec) }
            if let sampleRate {
                let khz = sampleRate / 1000
                parts.append(abs(khz - khz.rounded()) < 0.05 ? "\(Int(khz.rounded())) kHz" : String(format: "%.1f kHz", khz))
            }
        }
        if let bytes { parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }
}

/// Smooth scrubbing: at most one seek in flight. Targets that arrive while
/// it runs replace one another, and when it lands the newest goes next, so
/// the picture chases the pointer instead of queueing behind it.
final class SeekChaser {
    typealias Seek = (_ time: CMTime, _ tolerance: CMTime, _ done: @escaping () -> Void) -> Void
    private let seek: Seek
    /// The seek running now.
    private(set) var inFlight: CMTime?
    private var pending: (time: CMTime, tolerance: CMTime)?
    /// Called when the last seek has landed and nothing waits.
    var onIdle: (() -> Void)?
    /// While the pointer moves fast, frames near the target will do.
    static let fastTolerance = CMTime(seconds: 0.2, preferredTimescale: 600)

    init(seek: @escaping Seek) { self.seek = seek }

    var isIdle: Bool { inFlight == nil && pending == nil }
    /// The newest target asked for.
    var target: CMTime? { pending?.time ?? inFlight }

    func chase(_ time: CMTime, exact: Bool) {
        pending = (time, exact ? .zero : Self.fastTolerance)
        if inFlight == nil { next() }
    }

    /// Forgets anything waiting (a new file, say); the running seek still lands.
    func reset() { pending = nil }

    private func next() {
        guard let (time, tolerance) = pending else {
            inFlight = nil
            onIdle?()
            return
        }
        pending = nil
        inFlight = time
        seek(time, tolerance) { [weak self] in self?.next() }
    }
}

/// The player's timeline: a thin track, what has played, and a knob. Drag
/// to scrub; slow movement seeks exactly, fast movement to nearby frames.
final class MediaScrubber: NSView {
    var duration: Double = 0 { didSet { needsDisplay = true } }
    /// Seconds.
    var position: Double = 0 { didSet { if position != oldValue { needsDisplay = true } } }
    var onBegin: (() -> Void)?
    var onScrub: ((_ seconds: Double, _ exact: Bool) -> Void)?
    var onEnd: (() -> Void)?
    private(set) var isScrubbing = false
    private var hovering = false { didSet { needsDisplay = true } }
    private var last: (x: CGFloat, time: TimeInterval)?
    private var settle: Timer?
    /// Points per second below which scrubbing seeks exactly.
    static let exactSpeed: CGFloat = 160
    private let knob: CGFloat = 11

    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 22) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    private var track: NSRect {
        NSRect(x: knob / 2, y: (bounds.midY - 2).rounded(), width: max(0, bounds.width - knob), height: 4)
    }

    private func seconds(at point: NSPoint) -> Double {
        guard duration > 0, track.width > 0 else { return 0 }
        return Double(min(1, max(0, (point.x - track.minX) / track.width))) * duration
    }

    override func draw(_ dirtyRect: NSRect) {
        let track = self.track
        let fraction = duration > 0 ? CGFloat(min(1, max(0, position / duration))) : 0
        Theme.foreground.withAlphaComponent(0.2).setFill()
        NSBezierPath(roundedRect: track, xRadius: 2, yRadius: 2).fill()
        var played = track
        played.size.width = track.width * fraction
        Theme.foreground.withAlphaComponent(0.85).setFill()
        NSBezierPath(roundedRect: played, xRadius: 2, yRadius: 2).fill()
        let side = hovering || isScrubbing ? knob + 2 : knob
        let center = NSPoint(x: track.minX + track.width * fraction, y: track.midY)
        let circle = NSRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.set()
        Theme.foreground.setFill()
        NSBezierPath(ovalIn: circle).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    override func mouseDown(with event: NSEvent) {
        guard duration > 0 else { return }
        isScrubbing = true
        onBegin?()
        let point = convert(event.locationInWindow, from: nil)
        last = (point.x, event.timestamp)
        position = seconds(at: point)
        onScrub?(position, true)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isScrubbing else { return }
        let point = convert(event.locationInWindow, from: nil)
        let speed: CGFloat
        if let last, event.timestamp > last.time {
            speed = abs(point.x - last.x) / CGFloat(event.timestamp - last.time)
        } else {
            speed = 0
        }
        last = (point.x, event.timestamp)
        position = seconds(at: point)
        onScrub?(position, speed < Self.exactSpeed)
        // When the pointer stops, the frame under it becomes exact.
        settle?.invalidate()
        settle = Timer.scheduledTimer(withTimeInterval: 0.12, repeats: false) { [weak self] _ in
            guard let self, self.isScrubbing else { return }
            self.onScrub?(self.position, true)
        }
    }

    override func mouseUp(with event: NSEvent) {
        guard isScrubbing else { return }
        settle?.invalidate()
        isScrubbing = false
        onScrub?(position, true)
        onEnd?()
        needsDisplay = true
    }
}

/// An audio file's picture: its cover art, or its waveform with what has
/// played drawn brighter. Clicking or dragging the waveform seeks.
final class MediaArtView: NSView {
    var artwork: CGImage? { didSet { needsDisplay = true } }
    var peaks: [Float]? { didSet { needsDisplay = true } }
    /// 0–1.
    var progress: Double = 0 { didSet { if abs(progress - oldValue) > 0.0005 { needsDisplay = true } } }
    var onSeek: ((_ fraction: Double, _ exact: Bool) -> Void)?
    var onBegin: (() -> Void)?
    var onEnd: (() -> Void)?

    override var mouseDownCanMoveWindow: Bool { false }
    override var isFlipped: Bool { false }

    /// The card's preferred size inside `available`.
    func preferredSize(in available: NSSize) -> NSSize {
        if let artwork, artwork.width > 0, artwork.height > 0 {
            let side = max(0, min(available.width, available.height, 420))
            let aspect = CGFloat(artwork.width) / CGFloat(artwork.height)
            return aspect >= 1 ? NSSize(width: side, height: side / aspect) : NSSize(width: side * aspect, height: side)
        }
        return NSSize(width: max(0, min(available.width, 720)), height: max(0, min(available.height, 180)))
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        if let artwork {
            NSGraphicsContext.saveGraphicsState()
            shape.addClip()
            NSGraphicsContext.current?.cgContext.interpolationQuality = .high
            NSGraphicsContext.current?.cgContext.draw(artwork, in: bounds)
            NSGraphicsContext.restoreGraphicsState()
            return
        }
        Theme.wash.withAlphaComponent(Theme.palette.isDark ? 0.06 : 0.045).setFill()
        shape.fill()
        Theme.wash.withAlphaComponent(0.08).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        let area = bounds.insetBy(dx: 24, dy: 28)
        let values = peaks ?? Array(repeating: 0.04, count: 120)
        guard area.width > 0, area.height > 0, !values.isEmpty else { return }
        let step = area.width / CGFloat(values.count)
        let bar = max(1, step * 0.6)
        let playedX = area.minX + area.width * CGFloat(progress)
        for (index, peak) in values.enumerated() {
            let height = max(bar, area.height * CGFloat(max(0.04, min(1, peak))))
            let x = area.minX + CGFloat(index) * step + (step - bar) / 2
            let rect = NSRect(x: x, y: area.midY - height / 2, width: bar, height: height)
            (x + bar / 2 <= playedX ? Theme.foreground.withAlphaComponent(0.85) : Theme.foreground.withAlphaComponent(0.22)).setFill()
            NSBezierPath(roundedRect: rect, xRadius: bar / 2, yRadius: bar / 2).fill()
        }
    }

    private var waveformArea: NSRect { bounds.insetBy(dx: 24, dy: 0) }
    private func fraction(_ event: NSEvent) -> Double {
        let point = convert(event.locationInWindow, from: nil)
        let area = waveformArea
        return area.width > 0 ? Double(min(1, max(0, (point.x - area.minX) / area.width))) : 0
    }
    override func mouseDown(with event: NSEvent) {
        guard artwork == nil else { super.mouseDown(with: event); return }
        onBegin?()
        onSeek?(fraction(event), true)
    }
    override func mouseDragged(with event: NSEvent) {
        guard artwork == nil else { return }
        onSeek?(fraction(event), false)
    }
    override func mouseUp(with event: NSEvent) {
        guard artwork == nil else { super.mouseUp(with: event); return }
        onSeek?(fraction(event), true)
        onEnd?()
    }
}

/// The view that shows the picture: an AVPlayerLayer, fit and turned by
/// AVFoundation, with rounded corners like the image viewer's.
private final class VideoSurface: NSView {
    let playerLayer = AVPlayerLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        playerLayer.videoGravity = .resizeAspect
        playerLayer.actions = ["bounds": NSNull(), "position": NSNull(), "frame": NSNull()]
        layer?.addSublayer(playerLayer)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }
    // Clicks fall through to the pane, which plays and pauses.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// A video or audio tab: AVFoundation playback with Catalog's own controls
/// on glass (no AVKit chrome), over the theme's backdrop. Assets load
/// asynchronously; a damaged file shows an error; the file is watched and
/// reloads in place; each file's position is kept across tab switches and
/// windows. Space or a click plays and pauses, ←/→ step a frame, J/K/L
/// shuttle, ↑/↓ change the volume, M mutes, F (or a double-click) toggles
/// full screen.
final class VideoPane: NSView, ThemeRefreshing {
    /// Scripting: `--video-time seconds` opens media at that time (paused).
    static var scriptedTime: Double?
    /// Where each file was left, so switching tabs (or windows) and back
    /// returns to the same moment.
    private static var positions: [String: Double] = [:]

    let player = AVPlayer()
    private let surface = VideoSurface()
    private let art = MediaArtView()
    private let message = NSTextField(labelWithString: "")
    private let openElsewhere = NSButton(title: "Open in Default App", target: nil, action: nil)
    private let messageStack: NSStackView
    private let controls = NSGlassEffectView()
    private let playButton = NSButton()
    private let timeLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")
    private let rateLabel = NSTextField(labelWithString: "")
    private let scrubber = MediaScrubber()
    private let loopButton = NSButton()
    private let muteButton = NSButton()
    private let volume = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let fullScreenButton = NSButton()
    private let editorGlass = NSGlassEffectView()
    private let editorButton = NSButton(title: "Open in Editor", target: nil, action: nil)

    private(set) var url: URL?
    private(set) var info: MediaInfo?
    /// Called when the file's information arrives or it fails to load.
    var onChange: (() -> Void)?
    private var generation = 0
    private var watcher: FileWatcher?
    private var timeObserver: Any?
    private var itemStatus: NSKeyValueObservation?
    private var playerStatus: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var hideTimer: Timer?
    private var controlsShown = true
    private var resumeAfterScrub = false
    private(set) var failed = false
    private lazy var chaser = SeekChaser { [weak self] time, tolerance, done in
        guard let self else { return }
        self.player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
            DispatchQueue.main.async { done() }
        }
    }

    private static let volumeKey = "mediaVolume", mutedKey = "mediaMuted", loopKey = "mediaLoop"
    private var loops: Bool {
        get { AppState.defaults.bool(forKey: Self.loopKey) }
        set { AppState.defaults.set(newValue, forKey: Self.loopKey) }
    }

    override init(frame: NSRect) {
        messageStack = NSStackView(views: [message, openElsewhere])
        super.init(frame: frame)
        wantsLayer = true
        player.actionAtItemEnd = .pause
        let defaults = AppState.defaults
        player.volume = defaults.object(forKey: Self.volumeKey) as? Float ?? 1
        player.isMuted = defaults.bool(forKey: Self.mutedKey)
        surface.playerLayer.player = player
        surface.layer?.cornerRadius = 10

        message.alignment = .center
        message.maximumNumberOfLines = 3
        message.lineBreakMode = .byWordWrapping
        openElsewhere.bezelStyle = .push
        openElsewhere.target = self; openElsewhere.action = #selector(openInDefaultApp)
        messageStack.orientation = .vertical
        messageStack.alignment = .centerX
        messageStack.spacing = 14
        messageStack.isHidden = true

        configure(playButton, "play.fill", "Play (Space)", #selector(togglePlay))
        configure(loopButton, "repeat", "Loop", #selector(toggleLoop))
        configure(muteButton, "speaker.wave.2.fill", "Mute (M)", #selector(toggleMute))
        configure(fullScreenButton, "arrow.up.left.and.arrow.down.right", "Full Screen (F)", #selector(toggleFullScreen))
        playButton.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        for label in [timeLabel, durationLabel, rateLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        rateLabel.isHidden = true
        volume.controlSize = .small
        volume.target = self; volume.action = #selector(volumeChanged)
        volume.doubleValue = Double(player.volume)
        volume.toolTip = "Volume (↑ ↓)"
        volume.widthAnchor.constraint(equalToConstant: 64).isActive = true
        scrubber.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scrubber.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        scrubber.onBegin = { [weak self] in self?.beginScrub() }
        scrubber.onScrub = { [weak self] seconds, exact in self?.scrub(to: seconds, exact: exact) }
        scrubber.onEnd = { [weak self] in self?.endScrub() }
        art.onBegin = { [weak self] in self?.beginScrub() }
        art.onSeek = { [weak self] fraction, exact in
            guard let self, let info = self.info else { return }
            self.scrubber.position = fraction * info.duration
            self.scrub(to: fraction * info.duration, exact: exact)
        }
        art.onEnd = { [weak self] in self?.endScrub() }

        let row = NSStackView(views: [playButton, timeLabel, scrubber, durationLabel, rateLabel, loopButton, muteButton, volume, fullScreenButton])
        row.spacing = 8
        row.setCustomSpacing(4, after: playButton)
        row.setCustomSpacing(4, after: muteButton)
        row.edgeInsets = NSEdgeInsets(top: 6, left: 10, bottom: 6, right: 12)
        controls.contentView = row
        controls.cornerRadius = 20

        editorButton.isBordered = false
        editorButton.image = NSImage(systemSymbolName: "film.stack", accessibilityDescription: nil)
        editorButton.imagePosition = .imageLeading
        editorButton.imageHugsTitle = true
        editorButton.target = self; editorButton.action = #selector(openInEditor)
        editorButton.toolTip = "Open in the video editor"
        let editorRow = NSStackView(views: [editorButton])
        editorRow.edgeInsets = NSEdgeInsets(top: 7, left: 12, bottom: 7, right: 13)
        editorGlass.contentView = editorRow
        editorGlass.cornerRadius = 16
        editorGlass.isHidden = true

        [surface, art, messageStack, controls, editorGlass].forEach(addSubview)
        surface.isHidden = true
        art.isHidden = true
        controls.isHidden = true
        applyTheme()

        playerStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.playStateChanged() }
        }
        rateObservation = player.observe(\.rate, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.updateRateLabel() }
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func configure(_ button: NSButton, _ symbol: String, _ label: String, _ action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.isBordered = false
        button.toolTip = label
        button.target = self
        button.action = action
        button.symbolConfiguration = .init(pointSize: 13, weight: .semibold)
        button.imageScaling = .scaleNone
        button.widthAnchor.constraint(equalToConstant: 24).isActive = true
        button.heightAnchor.constraint(equalToConstant: 26).isActive = true
    }

    func applyTheme() {
        appearance = NSAppearance(named: Theme.palette.isDark ? .darkAqua : .aqua)
        message.font = Theme.interfaceFont(size: 14)
        message.textColor = Theme.secondary
        for label in [timeLabel, durationLabel] { label.textColor = Theme.foreground.withAlphaComponent(0.8) }
        rateLabel.textColor = Theme.foreground
        for button in [playButton, muteButton, fullScreenButton, editorButton] { button.contentTintColor = Theme.foreground }
        editorButton.font = Theme.interfaceFont(size: 12.5)
        editorButton.attributedTitle = NSAttributedString(string: "Open in Editor", attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: Theme.foreground,
        ])
        updateLoopButton()
        updateMuteSymbol()
        scrubber.needsDisplay = true
        art.needsDisplay = true
        updateBackground()
    }

    private func updateBackground() {
        // Full screen is a cinema: black. In a tab, the theme's backdrop.
        layer?.backgroundColor = isInFullScreenMode ? NSColor.black.cgColor : nil
        surface.layer?.cornerRadius = isInFullScreenMode ? 0 : 10
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Layout

    /// Where the picture (or the audio card) goes: clear of the page
    /// actions and the status line along the bottom.
    private var contentArea: NSRect {
        guard !isInFullScreenMode else { return bounds }
        // Room above for Open in Editor, when it shows.
        let top: CGFloat = editorGlass.isHidden ? 24 : 58
        return NSRect(x: 24, y: 54, width: max(0, bounds.width - 48), height: max(0, bounds.height - top - 54))
    }

    override func layout() {
        super.layout()
        let area = contentArea
        let barHeight: CGFloat = 38
        var barWidth = min(600, max(320, area.width - 2 * 96))
        if !isInFullScreenMode { barWidth = min(barWidth, max(0, bounds.width - 32)) }
        var barY = bounds.minY + 24
        if let info, info.hasVideo, let size = info.displaySize, size.width > 0, size.height > 0 {
            let scale = min(area.width / size.width, area.height / size.height)
            let fitted = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
            let frame = NSRect(x: (area.midX - fitted.width / 2).rounded(), y: (area.midY - fitted.height / 2).rounded(),
                               width: fitted.width, height: fitted.height)
            surface.frame = frame
            // The bar floats over the picture's lower edge, as QuickTime's
            // does, no wider than the picture (unless that's too narrow).
            barY = max(bounds.minY + 16, frame.minY + 16)
            barWidth = min(barWidth, max(340, frame.width - 32))
        } else {
            // Audio: the card above, the bar beneath it, centered together.
            let available = NSSize(width: area.width, height: max(0, area.height - barHeight - 24))
            let size = art.preferredSize(in: available)
            let total = size.height + 24 + barHeight
            let top = (area.midY + total / 2).rounded()
            art.frame = NSRect(x: (area.midX - size.width / 2).rounded(), y: top - size.height, width: size.width, height: size.height)
            barY = art.frame.minY - 24 - barHeight
            barWidth = min(barWidth, max(320, size.width))
        }
        // A narrow bar keeps the timeline; the volume slider goes (↑/↓ and M still work).
        volume.isHidden = barWidth < 440
        controls.frame = NSRect(x: (area.midX - barWidth / 2).rounded(), y: barY.rounded(), width: barWidth, height: barHeight)
        let editorSize = editorGlass.fittingSize
        editorGlass.frame = NSRect(x: bounds.maxX - editorSize.width - 16, y: bounds.maxY - editorSize.height - 14,
                                   width: editorSize.width, height: editorSize.height)
        let fitting = messageStack.fittingSize
        let width = min(max(fitting.width, 320), bounds.width - 40)
        messageStack.frame = NSRect(x: ((bounds.width - width) / 2).rounded(), y: ((bounds.height - fitting.height) / 2).rounded(),
                                    width: width, height: fitting.height)
    }

    // MARK: Loading

    /// Shows the file at `url`, loading its asset asynchronously.
    func show(_ url: URL) {
        suspend()
        self.url = url
        generation += 1
        let start = Self.scriptedTime ?? Self.positions[url.standardizedFileURL.path]
        load(url, token: generation, at: start, play: false)
        watcher = FileWatcher(url: url) { [weak self] in self?.reload() }
        updateEditorButton()
    }

    /// Stops, remembering the position, and lets go of the file.
    func suspend() {
        rememberPosition()
        if isInFullScreenMode { exitFullScreenMode(options: nil); updateBackground() }
        player.pause()
        generation += 1
        watcher = nil
        hideTimer?.invalidate()
        detachItem()
        url = nil
        info = nil
        failed = false
        art.artwork = nil
        art.peaks = nil
        art.progress = 0
        surface.isHidden = true
        art.isHidden = true
        controls.isHidden = true
        messageStack.isHidden = true
        editorGlass.isHidden = true
        NSCursor.setHiddenUntilMouseMoves(false)
    }

    private func detachItem() {
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        itemStatus = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        chaser.reset()
        player.replaceCurrentItem(with: nil)
    }

    private func rememberPosition() {
        guard let url, let info, player.currentItem != nil else { return }
        let time = player.currentTime().seconds
        guard time.isFinite else { return }
        // Finished media starts over next time.
        Self.positions[url.standardizedFileURL.path] = time >= info.duration - 0.1 ? 0 : time
    }

    /// The file changed on disk: load it again, at the same moment, playing
    /// if it was.
    private func reload() {
        guard let url else { return }
        let playing = player.rate != 0
        rememberPosition()
        generation += 1
        load(url, token: generation, at: Self.positions[url.standardizedFileURL.path], play: playing)
    }

    private func load(_ url: URL, token: Int, at start: Double?, play: Bool) {
        let asset = AVURLAsset(url: url)
        Task { @MainActor [weak self] in
            let loaded = try? await MediaInfo.load(asset)
            guard let self, self.generation == token else { return }
            guard let loaded else { self.showError(); return }
            self.present(asset, info: loaded, at: start, play: play)
        }
    }

    private func present(_ asset: AVAsset, info: MediaInfo, at start: Double?, play: Bool) {
        detachItem()
        self.info = info
        failed = false
        messageStack.isHidden = true
        let item = AVPlayerItem(asset: asset)
        itemStatus = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            DispatchQueue.main.async { self?.showError() }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.playedToEnd() }
        }
        player.replaceCurrentItem(with: item)
        // A remembered (or scripted) moment inside the file; else the start.
        let begin = start.flatMap { $0 > 0 && $0 < info.duration ? $0 : nil } ?? 0
        if begin > 0 {
            player.seek(to: CMTime(seconds: begin, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time) }
        }
        scrubber.duration = info.duration
        scrubber.position = begin
        durationLabel.stringValue = MediaThumbnail.format(info.duration)
        tick(CMTime(seconds: begin, preferredTimescale: 600))
        surface.isHidden = !info.hasVideo
        art.isHidden = info.hasVideo
        controls.isHidden = false
        fullScreenButton.isHidden = !info.hasVideo
        if !info.hasVideo, let url { loadArt(url, token: generation) }
        updateEditorButton()
        showControls()
        needsLayout = true
        if play { player.play() }
        onChange?()
    }

    /// An audio file's artwork, else its waveform, read off the main thread.
    private func loadArt(_ url: URL, token: Int) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let artwork = MediaThumbnail.artwork(url, pixels: 1024)
            let peaks = artwork == nil ? MediaWaveform.peaks(url, count: 140) : nil
            DispatchQueue.main.async {
                guard let self, self.generation == token else { return }
                self.art.artwork = artwork
                self.art.peaks = peaks
                self.needsLayout = true
            }
        }
    }

    private func showError() {
        guard let url else { return }
        detachItem()
        info = nil
        failed = true
        surface.isHidden = true
        art.isHidden = true
        controls.isHidden = true
        editorGlass.isHidden = true
        message.stringValue = "“\(url.lastPathComponent)” can’t be played. It may be damaged, or in a format macOS can’t play."
        openElsewhere.isHidden = !FileManager.default.fileExists(atPath: url.path)
        messageStack.isHidden = false
        needsLayout = true
        onChange?()
    }

    @objc private func openInDefaultApp() {
        guard let url else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openInEditor() {
        guard let url else { return }
        player.pause()
        VideoEditorLauncher.open(url, from: window)
    }

    /// The editor button shows only once the editor has registered.
    func updateEditorButton() {
        editorGlass.isHidden = !(VideoEditorLauncher.isAvailable && info != nil && !failed)
        needsLayout = true
    }

    /// The status line's text, once the file's information has loaded.
    func status(name: String) -> String? {
        guard let info, let url else { return nil }
        let bytes = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber
        return info.status(name: name, bytes: bytes?.int64Value)
    }

    // MARK: Playback

    private func tick(_ time: CMTime) {
        guard let info else { return }
        var seconds = time.seconds
        guard seconds.isFinite else { return }
        if !scrubber.isScrubbing { scrubber.position = seconds } else { seconds = scrubber.position }
        // At the very end, say the whole length rather than a second short.
        timeLabel.stringValue = seconds >= info.duration - 0.05
            ? MediaThumbnail.format(info.duration) : MediaThumbnail.format(seconds, rounding: .down)
        art.progress = info.duration > 0 ? seconds / info.duration : 0
    }

    private var isPlaying: Bool { player.rate != 0 }

    private var atEnd: Bool {
        guard let info else { return false }
        return player.currentTime().seconds >= info.duration - 0.05
    }

    @objc func togglePlay() {
        guard player.currentItem != nil, info != nil else { NSSound.beep(); return }
        if isPlaying {
            player.pause()
        } else {
            if atEnd { player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) }
            player.play()
        }
        showControls()
    }

    private func playedToEnd() {
        if loops {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
                guard finished else { return }
                DispatchQueue.main.async { self?.player.play() }
            }
        } else {
            showControls()
        }
    }

    private func playStateChanged() {
        let playing = player.timeControlStatus != .paused
        let symbol = playing ? "pause.fill" : "play.fill"
        playButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: playing ? "Pause" : "Play")
        playButton.toolTip = playing ? "Pause (Space)" : "Play (Space)"
        if playing { scheduleHide() } else { showControls() }
        updateRateLabel()
    }

    private func updateRateLabel() {
        let rate = player.rate
        let shuttling = rate != 0 && rate != 1
        rateLabel.isHidden = !shuttling
        if shuttling {
            let magnitude = abs(rate)
            let text = magnitude == magnitude.rounded() ? "\(Int(magnitude))×" : String(format: "%.1f×", magnitude)
            rateLabel.stringValue = (rate < 0 ? "◀︎ " : "") + text
        }
    }

    /// One frame forward or back (a tenth of a second for audio), paused.
    func step(_ frames: Int) {
        guard let item = player.currentItem, let info else { NSSound.beep(); return }
        player.pause()
        if info.hasVideo, frames > 0 ? item.canStepForward : item.canStepBackward {
            item.step(byCount: frames)
        } else {
            let target = max(0, min(info.duration, player.currentTime().seconds + Double(frames) * (info.hasVideo ? 1 / (info.fps ?? 30) : 0.1)))
            player.seek(to: CMTime(seconds: target, preferredTimescale: 6000), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        showControls()
    }

    /// J/L: play backward/forward, faster with each press (1×, 2×, 4×, 8×);
    /// K stops.
    func shuttle(_ direction: Int) {
        guard let item = player.currentItem else { NSSound.beep(); return }
        let rate = player.rate
        var next: Float
        if direction > 0 {
            next = rate <= 0 ? 1 : min(8, rate * 2)
            if next > 2, !item.canPlayFastForward { next = 2 }
        } else {
            guard item.canPlayReverse else { NSSound.beep(); return }
            next = rate >= 0 ? -1 : max(-8, rate * 2)
            if next < -1, !item.canPlayFastReverse { next = -1 }
        }
        if direction > 0, atEnd { player.seek(to: .zero) }
        player.rate = next
        showControls()
    }

    // MARK: Scrubbing

    private func beginScrub() {
        resumeAfterScrub = isPlaying
        player.pause()
        showControls()
    }

    private func scrub(to seconds: Double, exact: Bool) {
        chaser.chase(CMTime(seconds: seconds, preferredTimescale: 6000), exact: exact)
        tick(CMTime(seconds: seconds, preferredTimescale: 6000))
    }

    private func endScrub() {
        if resumeAfterScrub { player.play() }
        resumeAfterScrub = false
    }

    // MARK: Volume, loop, full screen

    @objc private func volumeChanged() {
        player.volume = Float(volume.doubleValue)
        if player.isMuted, volume.doubleValue > 0 { player.isMuted = false }
        saveVolume()
    }

    func nudgeVolume(_ delta: Float) {
        player.volume = max(0, min(1, player.volume + delta))
        player.isMuted = false
        volume.doubleValue = Double(player.volume)
        saveVolume()
        showControls()
    }

    @objc func toggleMute() {
        player.isMuted.toggle()
        saveVolume()
        showControls()
    }

    private func saveVolume() {
        AppState.defaults.set(player.volume, forKey: Self.volumeKey)
        AppState.defaults.set(player.isMuted, forKey: Self.mutedKey)
        updateMuteSymbol()
    }

    private func updateMuteSymbol() {
        let symbol = player.isMuted || player.volume == 0 ? "speaker.slash.fill"
            : player.volume < 0.34 ? "speaker.wave.1.fill" : player.volume < 0.67 ? "speaker.wave.2.fill" : "speaker.wave.3.fill"
        muteButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: player.isMuted ? "Unmute" : "Mute")
        muteButton.toolTip = player.isMuted ? "Unmute (M)" : "Mute (M)"
    }

    @objc func toggleLoop() {
        loops.toggle()
        updateLoopButton()
        showControls()
    }

    private func updateLoopButton() {
        loopButton.contentTintColor = loops ? NSColor.controlAccentColor : Theme.foreground.withAlphaComponent(0.45)
        loopButton.toolTip = loops ? "Loop: On" : "Loop: Off"
    }

    @objc func toggleFullScreen() {
        guard info?.hasVideo == true else { NSSound.beep(); return }
        if isInFullScreenMode {
            exitFullScreenMode(options: nil)
        } else {
            enterFullScreenMode(window?.screen ?? NSScreen.main ?? NSScreen.screens[0],
                                withOptions: [.fullScreenModeAllScreens: false])
        }
        updateBackground()
        let symbol = isInFullScreenMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
        fullScreenButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        fullScreenButton.toolTip = isInFullScreenMode ? "Exit Full Screen (Esc)" : "Full Screen (F)"
        window?.makeFirstResponder(self)
        needsLayout = true
        showControls()
    }

    // MARK: Controls fading

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseMoved(with event: NSEvent) { showControls() }
    override func mouseEntered(with event: NSEvent) { showControls() }
    override func mouseExited(with event: NSEvent) { if isPlaying { scheduleHide(after: 0.6) } }

    private func showControls() {
        hideTimer?.invalidate()
        if !controlsShown {
            controlsShown = true
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.18
                controls.animator().alphaValue = 1
                editorGlass.animator().alphaValue = 1
            }
        }
        if isPlaying { scheduleHide() }
    }

    /// While playing, the controls fade after a moment without the pointer
    /// moving (not while it rests on them, or while scrubbing). Audio keeps
    /// its controls: there's no picture to uncover.
    private func scheduleHide(after delay: TimeInterval = 2.2) {
        hideTimer?.invalidate()
        hideTimer = Timer.scheduledTimer(withTimeInterval: delay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.hideControlsIfIdle() }
        }
    }

    private func hideControlsIfIdle() {
        guard isPlaying, controlsShown, info?.hasVideo == true, !scrubber.isScrubbing, let window else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        if controls.frame.contains(point) || editorGlass.frame.contains(point) { scheduleHide(); return }
        controlsShown = false
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.45
            controls.animator().alphaValue = 0
            editorGlass.animator().alphaValue = 0
        }
        if bounds.contains(point) { NSCursor.setHiddenUntilMouseMoves(true) }
    }

    // MARK: Events

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard info != nil else { return }
        // A click plays or pauses; a double-click (the second click
        // undoing the first) toggles full screen.
        togglePlay()
        if event.clickCount == 2 { toggleFullScreen() }
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty, info != nil else { super.keyDown(with: event); return }
        switch event.keyCode {
        case 49: togglePlay()
        case 123: step(-1)
        case 124: step(1)
        case 126: nudgeVolume(0.1)
        case 125: nudgeVolume(-0.1)
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "j": shuttle(-1)
            case "k": player.pause(); showControls()
            case "l": shuttle(1)
            case "m": toggleMute()
            case "f": toggleFullScreen()
            default: super.keyDown(with: event)
            }
        }
    }

    override func cancelOperation(_ sender: Any?) {
        if isInFullScreenMode { toggleFullScreen() } else { super.cancelOperation(sender) }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url else { return nil }
        let menu = NSMenu()
        if VideoEditorLauncher.isAvailable, info != nil {
            let item = NSMenuItem(title: "Open in Editor", action: #selector(openInEditor), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            menu.addItem(.separator())
        }
        ImageClipboard.menuItems(for: url).forEach(menu.addItem)
        return menu.items.isEmpty ? nil : menu
    }
}
