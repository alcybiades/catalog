import AppKit
import AVFoundation

/// What an audio file says about itself: its tags (title, artist, album,
/// cover art) and its format, read asynchronously from the asset.
struct AudioDetails: Equatable {
    var duration: Double = 0
    var title: String?
    var artist: String?
    var album: String?
    var hasArtwork = false
    /// "AAC", "MP3", "PCM", "FLAC", …
    var codec: String?
    var sampleRate: Double?
    var channels: Int?
    /// PCM's bit depth (16, 24, 32); nil for compressed formats.
    var bitDepth: Int?
    /// Bits a second, as encoded.
    var bitrate: Double?
    var bytes: Int64?

    struct Unplayable: Error {}

    /// The details and the cover art's bytes (decoded by the caller, off the
    /// main thread).
    static func load(_ asset: AVURLAsset) async throws -> (AudioDetails, artwork: Data?) {
        let (duration, playable, metadata) = try await asset.load(.duration, .isPlayable, .commonMetadata)
        guard playable, let track = try await asset.loadTracks(withMediaType: .audio).first else { throw Unplayable() }
        var details = AudioDetails()
        details.duration = duration.isNumeric ? max(0, duration.seconds) : 0
        func text(_ identifier: AVMetadataIdentifier) async -> String? {
            guard let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: identifier).first,
                  let value = try? await item.load(.stringValue) else { return nil }
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        details.title = await text(.commonIdentifierTitle)
        details.artist = await text(.commonIdentifierArtist)
        details.album = await text(.commonIdentifierAlbumName)
        var artwork: Data?
        if let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first,
           let data = try? await item.load(.dataValue), !data.isEmpty {
            artwork = data
            details.hasArtwork = true
        }
        let (formats, rate) = try await track.load(.formatDescriptions, .estimatedDataRate)
        if let format = formats.first {
            details.codec = MediaInfo.codecName(CMFormatDescriptionGetMediaSubType(format))
            if let stream = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee {
                if stream.mSampleRate > 0 { details.sampleRate = stream.mSampleRate }
                if stream.mChannelsPerFrame > 0 { details.channels = Int(stream.mChannelsPerFrame) }
                if stream.mFormatID == kAudioFormatLinearPCM, stream.mBitsPerChannel > 0 { details.bitDepth = Int(stream.mBitsPerChannel) }
            }
        }
        if rate > 0 {
            details.bitrate = Double(rate)
        } else if let sampleRate = details.sampleRate, let channels = details.channels, let depth = details.bitDepth {
            details.bitrate = sampleRate * Double(channels * depth)
        }
        if let size = (try? FileManager.default.attributesOfItem(atPath: asset.url.path))?[.size] as? NSNumber {
            details.bytes = size.int64Value
        }
        return (details, artwork)
    }

    static func formatRate(_ hertz: Double) -> String {
        let khz = hertz / 1000
        return abs(khz - khz.rounded()) < 0.05 ? "\(Int(khz.rounded())) kHz" : String(format: "%.1f kHz", khz)
    }

    static func formatChannels(_ count: Int) -> String {
        switch count {
        case 1: "Mono"
        case 2: "Stereo"
        case 6: "5.1"
        case 8: "7.1"
        default: "\(count) channels"
        }
    }

    static func formatBitrate(_ bits: Double) -> String {
        bits >= 1_000_000 ? String(format: "%.1f Mbps", bits / 1_000_000) : "\(Int((bits / 1000).rounded())) kbps"
    }

    /// "AAC · 44.1 kHz · Stereo · 256 kbps", "PCM 24-bit · 48 kHz · Mono · 1152 kbps".
    var formatParts: [String] {
        var parts: [String] = []
        if let codec { parts.append(bitDepth.map { "\(codec) \($0)-bit" } ?? codec) }
        if let sampleRate { parts.append(Self.formatRate(sampleRate)) }
        if let channels { parts.append(Self.formatChannels(channels)) }
        if let bitrate { parts.append(Self.formatBitrate(bitrate)) }
        return parts
    }

    /// The status line: name · duration · format · file size.
    func status(name: String) -> String {
        var parts = [name, MediaThumbnail.format(duration)] + formatParts
        if let bytes { parts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
        return parts.joined(separator: " · ")
    }

    /// "Artist — Album", or whichever is known.
    var byline: String? {
        let parts = [artist, album].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " — ")
    }

    /// What the assistant is told about the open audio tab.
    func agentSummary(position: Double, playing: Bool, rate: Float, loops: Bool) -> String {
        var facts = ["duration \(MediaThumbnail.format(duration)) (\(String(format: "%.2f", duration)) s)"]
        let format = formatParts.joined(separator: ", ")
        if !format.isEmpty { facts.append(format) }
        if let bytes { facts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
        var tags: [String] = []
        if let title { tags.append("title “\(title)”") }
        if let artist { tags.append("artist “\(artist)”") }
        if let album { tags.append("album “\(album)”") }
        if hasArtwork { tags.append("has cover art") }
        var line = "Audio: " + facts.joined(separator: "; ")
        line += tags.isEmpty ? ". No title or artist tags." : ". Tags: " + tags.joined(separator: ", ") + "."
        let rateText = rate == rate.rounded() ? "\(Int(rate))×" : String(format: "%g×", rate)
        line += " Player: \(playing ? "playing" : "paused") at \(MediaThumbnail.format(position, rounding: .down)) (\(String(format: "%.1f", position)) s), speed \(rateText), loop \(loops ? "on" : "off")."
        return line
    }
}

/// The audio tab's waveform: the whole file, what has played drawn
/// brighter, a playhead, and the time under the pointer. Click or drag to
/// seek. A waveform still being read shows what it has so far, with a
/// baseline where the rest will be.
final class AudioWaveformView: NSView {
    var waveform: AudioWaveform? { didSet { if waveform != oldValue { columnsKey = nil; needsDisplay = true } } }
    /// Seconds.
    var duration: Double = 0 { didSet { if duration != oldValue { needsDisplay = true } } }
    /// Seconds.
    var position: Double = 0 {
        didSet {
            guard position != oldValue else { return }
            // Only the strip the playhead crossed changes.
            let old = x(for: oldValue), new = x(for: position)
            setNeedsDisplay(NSRect(x: min(old, new) - 4, y: bounds.minY, width: abs(new - old) + 8, height: bounds.height))
        }
    }
    var onSeek: ((_ seconds: Double) -> Void)?
    private(set) var isScrubbing = false
    private var hoverX: CGFloat? { didSet { if hoverX != oldValue { needsDisplay = true } } }
    private var columnsKey: (count: Int, height: CGFloat)?
    private var columns: [Peak] = []
    private var gain: Float = 1

    override var isFlipped: Bool { false }
    override var mouseDownCanMoveWindow: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    /// Where the waveform is drawn.
    var area: NSRect { bounds.insetBy(dx: 18, dy: 16) }

    func x(for seconds: Double) -> CGFloat {
        let area = self.area
        guard duration > 0 else { return area.minX }
        return area.minX + area.width * CGFloat(min(1, max(0, seconds / duration)))
    }

    func seconds(at x: CGFloat) -> Double {
        let area = self.area
        guard duration > 0, area.width > 0 else { return 0 }
        return Double(min(1, max(0, (x - area.minX) / area.width))) * duration
    }

    /// One min/max per device pixel across the area (recomputed on resize
    /// or when more of the file has been read).
    func columnPeaks() -> [Peak] {
        let scale = window?.backingScaleFactor ?? 2
        let count = max(1, Int(area.width * scale))
        if let key = columnsKey, key.count == count { return columns }
        guard let waveform else { return [] }
        columns = WaveformReducer.columns(waveform.peaks, count: count)
        gain = WaveformReducer.gain(waveform.peaks)
        columnsKey = (count, area.height)
        return columns
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        columnsKey = nil
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        columnsKey = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let card = NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12)
        Theme.wash.withAlphaComponent(Theme.palette.isDark ? 0.06 : 0.045).setFill()
        card.fill()
        Theme.wash.withAlphaComponent(0.08).setStroke()
        card.lineWidth = 1
        card.stroke()
        let area = self.area
        guard area.width > 1, area.height > 1, let context = NSGraphicsContext.current?.cgContext else { return }
        let peaks = columnPeaks()
        let mid = area.midY, half = area.height / 2
        let step = peaks.isEmpty ? 0 : area.width / CGFloat(peaks.count)
        let thin = 1 / (window?.backingScaleFactor ?? 2)

        // The envelope, one path per run of read columns; a baseline elsewhere.
        let shape = CGMutablePath(), baseline = CGMutablePath()
        var index = 0
        let minimumHalf = max(thin, 0.5)
        while index < peaks.count {
            let read = !WaveformReducer.isUnread(peaks[index])
            var end = index
            while end < peaks.count, WaveformReducer.isUnread(peaks[end]) != read { end += 1 }
            let x0 = area.minX + CGFloat(index) * step, x1 = area.minX + CGFloat(end) * step
            if read {
                shape.move(to: CGPoint(x: x0, y: mid + max(minimumHalf, CGFloat(peaks[index].max * gain) * half)))
                for column in index..<end {
                    let top = mid + max(minimumHalf, CGFloat(min(1, peaks[column].max * gain)) * half)
                    shape.addLine(to: CGPoint(x: area.minX + (CGFloat(column) + 0.5) * step, y: top))
                }
                shape.addLine(to: CGPoint(x: x1, y: mid + max(minimumHalf, CGFloat(min(1, peaks[end - 1].max * gain)) * half)))
                shape.addLine(to: CGPoint(x: x1, y: mid + min(-minimumHalf, CGFloat(max(-1, peaks[end - 1].min * gain)) * half)))
                for column in (index..<end).reversed() {
                    let bottom = mid + min(-minimumHalf, CGFloat(max(-1, peaks[column].min * gain)) * half)
                    shape.addLine(to: CGPoint(x: area.minX + (CGFloat(column) + 0.5) * step, y: bottom))
                }
                shape.addLine(to: CGPoint(x: x0, y: mid + min(-minimumHalf, CGFloat(max(-1, peaks[index].min * gain)) * half)))
                shape.closeSubpath()
            } else {
                baseline.addRect(CGRect(x: x0, y: mid - thin / 2, width: x1 - x0, height: thin))
            }
            index = end
        }
        if peaks.isEmpty { baseline.addRect(CGRect(x: area.minX, y: mid - thin / 2, width: area.width, height: thin)) }
        let playX = x(for: position)
        context.saveGState()
        context.addPath(baseline)
        context.setFillColor(Theme.foreground.withAlphaComponent(0.25).cgColor)
        context.fillPath()
        context.addPath(shape)
        context.setFillColor(Theme.foreground.withAlphaComponent(Theme.palette.isDark ? 0.3 : 0.26).cgColor)
        context.fillPath()
        // What has played, brighter.
        context.clip(to: CGRect(x: area.minX - 1, y: bounds.minY, width: max(0, playX - area.minX + 1), height: bounds.height))
        context.addPath(shape)
        context.setFillColor(Theme.foreground.withAlphaComponent(0.85).cgColor)
        context.fillPath()
        context.restoreGState()

        // The playhead, once there's something to play.
        if duration > 0 {
            context.setFillColor(Theme.foreground.cgColor)
            context.fill(CGRect(x: (playX - 0.75).rounded(.down), y: area.minY - 6, width: 1.5, height: area.height + 12))
        }
        // The time under the pointer.
        if let hoverX, duration > 0, !isScrubbing {
            let x = min(area.maxX, max(area.minX, hoverX))
            context.setFillColor(Theme.foreground.withAlphaComponent(0.4).cgColor)
            context.fill(CGRect(x: x - thin / 2, y: area.minY - 6, width: thin, height: area.height + 12))
            let label = NSAttributedString(string: MediaThumbnail.format(seconds(at: x), rounding: .down), attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium),
                .foregroundColor: Theme.foreground.withAlphaComponent(0.85),
            ])
            let size = label.size()
            let originX = x + 5 + size.width > bounds.maxX - 6 ? x - 5 - size.width : x + 5
            label.draw(at: NSPoint(x: originX, y: bounds.maxY - size.height - 4))
        }
    }

    // MARK: Pointer

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
    }
    override func mouseMoved(with event: NSEvent) { hoverX = convert(event.locationInWindow, from: nil).x }
    override func mouseExited(with event: NSEvent) { hoverX = nil }

    override func mouseDown(with event: NSEvent) {
        guard duration > 0 else { return }
        window?.makeFirstResponder(superview)
        isScrubbing = true
        seek(event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard isScrubbing else { return }
        seek(event)
    }

    override func mouseUp(with event: NSEvent) {
        guard isScrubbing else { return }
        seek(event)
        isScrubbing = false
        needsDisplay = true
    }

    private func seek(_ event: NSEvent) {
        let target = seconds(at: convert(event.locationInWindow, from: nil).x)
        position = target
        onSeek?(target)
    }
}

/// An audio tab: the file's tags and cover art, its format, a large
/// waveform to click and drag through, and the media player's transport
/// (on glass, as for video) with a speed menu. Space plays and pauses,
/// ←/→ seek 5 s (⇧ for 1 s), J/K/L shuttle, ↑/↓ change the volume, M mutes.
/// The asset and its waveform load off the main thread; the file is watched
/// and reloads in place only when it really changes; playback stops when
/// the tab closes or another takes its place.
final class AudioPane: NSView, ThemeRefreshing {
    /// Where each file was left, so switching tabs and back returns there.
    private static var positions: [String: Double] = [:]
    /// The speed chosen last (kept while the app runs).
    private static var preferredRate: Float = 1
    static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    let player = AVPlayer()
    let waveformView = AudioWaveformView()
    private let artView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let bylineLabel = NSTextField(labelWithString: "")
    private let formatLabel = NSTextField(labelWithString: "")
    private let header: NSStackView
    private let headerText: NSStackView
    private let message = NSTextField(labelWithString: "")
    private let openElsewhere = NSButton(title: "Open in Default App", target: nil, action: nil)
    private let messageStack: NSStackView
    private let controls = NSGlassEffectView()
    private let playButton = NSButton()
    private let timeLabel = NSTextField(labelWithString: "0:00")
    private let durationLabel = NSTextField(labelWithString: "0:00")
    private let scrubber = MediaScrubber()
    private let rateButton = NSButton()
    private let loopButton = NSButton()
    private let muteButton = NSButton()
    private let volume = NSSlider(value: 1, minValue: 0, maxValue: 1, target: nil, action: nil)
    private let editorGlass = NSGlassEffectView()
    private let editorButton = NSButton(title: "Open in Editor", target: nil, action: nil)

    private(set) var url: URL?
    private(set) var details: AudioDetails?
    private(set) var failed = false
    /// How many times a file has been put on screen since `show` (the first
    /// load included): tests check that reading a file doesn't reload it.
    private(set) var presentations = 0
    /// Called when the file's details arrive or it fails to load.
    var onChange: (() -> Void)?
    private var generation = 0
    private var watcher: FileWatcher?
    private var version: DocumentFile.Version?
    private var waveformLoader: WaveformLoader?
    private var timeObserver: Any?
    private var itemStatus: NSKeyValueObservation?
    private var playerStatus: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private lazy var chaser = SeekChaser { [weak self] time, tolerance, done in
        guard let self else { return }
        self.player.seek(to: time, toleranceBefore: tolerance, toleranceAfter: tolerance) { _ in
            DispatchQueue.main.async { done() }
        }
    }

    // Shared with the video player, so volume, mute and loop carry across.
    private static let volumeKey = "mediaVolume", mutedKey = "mediaMuted", loopKey = "mediaLoop"
    var loops: Bool {
        get { AppState.defaults.bool(forKey: Self.loopKey) }
        set { AppState.defaults.set(newValue, forKey: Self.loopKey) }
    }

    override init(frame: NSRect) {
        headerText = NSStackView(views: [titleLabel, bylineLabel, formatLabel])
        header = NSStackView(views: [artView, headerText])
        messageStack = NSStackView(views: [message, openElsewhere])
        super.init(frame: frame)
        wantsLayer = true
        player.actionAtItemEnd = .pause
        let defaults = AppState.defaults
        player.volume = defaults.object(forKey: Self.volumeKey) as? Float ?? 1
        player.isMuted = defaults.bool(forKey: Self.mutedKey)
        player.defaultRate = Self.preferredRate

        artView.imageScaling = .scaleProportionallyUpOrDown
        artView.wantsLayer = true
        artView.layer?.cornerRadius = 8
        artView.layer?.cornerCurve = .continuous
        artView.layer?.masksToBounds = true
        artView.widthAnchor.constraint(equalToConstant: 96).isActive = true
        artView.heightAnchor.constraint(equalToConstant: 96).isActive = true
        artView.isHidden = true
        for label in [titleLabel, bylineLabel, formatLabel] {
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 1
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 3
        headerText.setCustomSpacing(8, after: bylineLabel)
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 16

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
        playButton.symbolConfiguration = .init(pointSize: 15, weight: .semibold)
        for label in [timeLabel, durationLabel] {
            label.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            label.setContentHuggingPriority(.required, for: .horizontal)
        }
        rateButton.isBordered = false
        rateButton.target = self; rateButton.action = #selector(showRateMenu)
        rateButton.toolTip = "Playback speed"
        rateButton.setContentHuggingPriority(.required, for: .horizontal)
        rateButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 34).isActive = true
        volume.controlSize = .small
        volume.target = self; volume.action = #selector(volumeChanged)
        volume.doubleValue = Double(player.volume)
        volume.toolTip = "Volume (↑ ↓)"
        volume.widthAnchor.constraint(equalToConstant: 64).isActive = true
        scrubber.setContentHuggingPriority(.defaultLow, for: .horizontal)
        scrubber.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        scrubber.onScrub = { [weak self] seconds, exact in self?.scrub(to: seconds, exact: exact) }
        waveformView.onSeek = { [weak self] seconds in self?.scrub(to: seconds, exact: true) }

        let row = NSStackView(views: [playButton, timeLabel, scrubber, durationLabel, rateButton, loopButton, muteButton, volume])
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

        [header, waveformView, controls, messageStack, editorGlass].forEach(addSubview)
        header.isHidden = true
        waveformView.isHidden = true
        controls.isHidden = true
        applyTheme()
        updateRateButton()

        playerStatus = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { self?.playStateChanged() }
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
        titleLabel.font = .systemFont(ofSize: 22, weight: .semibold)
        titleLabel.textColor = Theme.foreground
        bylineLabel.font = Theme.interfaceFont(size: 14)
        bylineLabel.textColor = Theme.foreground.withAlphaComponent(0.75)
        formatLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        formatLabel.textColor = Theme.secondary
        message.font = Theme.interfaceFont(size: 14)
        message.textColor = Theme.secondary
        for label in [timeLabel, durationLabel] { label.textColor = Theme.foreground.withAlphaComponent(0.8) }
        for button in [playButton, muteButton, editorButton] { button.contentTintColor = Theme.foreground }
        editorButton.attributedTitle = NSAttributedString(string: "Open in Editor", attributes: [
            .font: NSFont.systemFont(ofSize: 12.5, weight: .medium), .foregroundColor: Theme.foreground,
        ])
        updateRateButton()
        updateLoopButton()
        updateMuteSymbol()
        scrubber.needsDisplay = true
        waveformView.needsDisplay = true
    }

    override var acceptsFirstResponder: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    // MARK: Layout

    override func layout() {
        super.layout()
        // A centred column, no wider than reads well; the header above the
        // waveform, the transport beneath it.
        let top: CGFloat = editorGlass.isHidden ? 28 : 62
        let column = NSRect(x: 0, y: 54, width: bounds.width, height: max(0, bounds.height - top - 54))
        let width = max(0, min(column.width - 64, 1100))
        let x = (bounds.midX - width / 2).rounded()
        let headerHeight = header.isHidden ? 0 : max(artView.isHidden ? 0 : 96, header.fittingSize.height)
        let barHeight: CGFloat = 38
        let gaps: CGFloat = (header.isHidden ? 0 : 28) + 22
        let waveHeight = max(80, min(340, column.height - headerHeight - barHeight - gaps))
        let total = headerHeight + waveHeight + barHeight + gaps
        var y = (column.midY + total / 2).rounded()
        if !header.isHidden {
            header.frame = NSRect(x: x, y: y - headerHeight, width: width, height: headerHeight)
            y -= headerHeight + 28
        }
        waveformView.frame = NSRect(x: x, y: y - waveHeight, width: width, height: waveHeight)
        y -= waveHeight + 22
        let barWidth = min(width, max(320, min(640, width)))
        volume.isHidden = barWidth < 460
        controls.frame = NSRect(x: (bounds.midX - barWidth / 2).rounded(), y: y - barHeight, width: barWidth, height: barHeight)
        let editorSize = editorGlass.fittingSize
        editorGlass.frame = NSRect(x: bounds.maxX - editorSize.width - 16, y: bounds.maxY - editorSize.height - 14,
                                   width: editorSize.width, height: editorSize.height)
        let fitting = messageStack.fittingSize
        let messageWidth = min(max(fitting.width, 320), bounds.width - 40)
        messageStack.frame = NSRect(x: ((bounds.width - messageWidth) / 2).rounded(), y: ((bounds.height - fitting.height) / 2).rounded(),
                                    width: messageWidth, height: fitting.height)
    }

    // MARK: Loading

    /// Shows the audio file at `url`, loading it asynchronously.
    func show(_ url: URL) {
        suspend()
        self.url = url
        presentations = 0
        let start = VideoPane.scriptedTime ?? Self.positions[url.standardizedFileURL.path]
        load(url, at: start, play: false)
        watcher = FileWatcher(url: url) { [weak self] in self?.reload() }
    }

    /// Stops, remembering the position, and lets go of the file.
    func suspend() {
        rememberPosition()
        player.pause()
        generation += 1
        watcher = nil
        version = nil
        waveformLoader?.cancel()
        waveformLoader = nil
        detachItem()
        url = nil
        details = nil
        failed = false
        artView.image = nil
        waveformView.waveform = nil
        waveformView.duration = 0
        waveformView.position = 0
        header.isHidden = true
        waveformView.isHidden = true
        controls.isHidden = true
        messageStack.isHidden = true
        editorGlass.isHidden = true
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
        guard let url, let details, player.currentItem != nil else { return }
        let time = player.currentTime().seconds
        guard time.isFinite else { return }
        Self.positions[url.standardizedFileURL.path] = time >= details.duration - 0.1 ? 0 : time
    }

    /// The file changed on disk: load it again at the same moment, playing
    /// if it was. Only a real change counts: reading a file (the waveform,
    /// the player) touches its access time, which the watcher sees as an
    /// attribute change, and reloading on that would read it again forever.
    private func reload() {
        guard let url else { return }
        let current = DocumentFile.Version(url)
        guard current != version else { return }
        AgentMediaLoader.log("audio reload \(url.lastPathComponent)")
        let playing = player.rate != 0
        rememberPosition()
        load(url, at: Self.positions[url.standardizedFileURL.path], play: playing)
    }

    private func load(_ url: URL, at start: Double?, play: Bool) {
        version = DocumentFile.Version(url)
        generation += 1
        let token = generation
        let asset = AVURLAsset(url: url)
        Task { @MainActor [weak self] in
            let loaded = try? await AudioDetails.load(asset)
            guard let self, self.generation == token else { return }
            guard let loaded else { self.showError(); return }
            self.present(asset, details: loaded.0, artwork: loaded.artwork, at: start, play: play, token: token)
        }
    }

    private func present(_ asset: AVURLAsset, details: AudioDetails, artwork: Data?, at start: Double?, play: Bool, token: Int) {
        detachItem()
        self.details = details
        failed = false
        presentations += 1
        messageStack.isHidden = true
        let item = AVPlayerItem(asset: asset)
        // Faster or slower keeps the pitch, for listening through takes.
        item.audioTimePitchAlgorithm = .spectral
        itemStatus = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            guard item.status == .failed else { return }
            DispatchQueue.main.async { self?.showError() }
        }
        endObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.playedToEnd() }
        }
        player.replaceCurrentItem(with: item)
        let begin = start.flatMap { $0 > 0 && $0 < details.duration ? $0 : nil } ?? 0
        if begin > 0 {
            player.seek(to: CMTime(seconds: begin, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        }
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30), queue: .main) { [weak self] time in
            MainActor.assumeIsolated { self?.tick(time.seconds) }
        }
        scrubber.duration = details.duration
        scrubber.position = begin
        waveformView.duration = details.duration
        durationLabel.stringValue = MediaThumbnail.format(details.duration)
        tick(begin)

        let name = asset.url.lastPathComponent
        titleLabel.stringValue = details.title ?? (name as NSString).deletingPathExtension
        bylineLabel.stringValue = details.byline ?? ""
        bylineLabel.isHidden = details.byline == nil
        var facts = details.formatParts
        if let bytes = details.bytes { facts.append(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) }
        // With a title from the tags, the file name goes in the facts.
        if details.title != nil { facts.insert(name, at: 0) }
        formatLabel.stringValue = facts.joined(separator: "  ·  ")
        header.isHidden = false
        waveformView.isHidden = false
        controls.isHidden = false
        loadArtwork(artwork, token: token)
        loadWaveform(asset.url, token: token)
        updateEditorButton()
        needsLayout = true
        if play { player.playImmediately(atRate: Self.preferredRate) }
        onChange?()
    }

    private func loadArtwork(_ data: Data?, token: Int) {
        artView.isHidden = true
        artView.image = nil
        guard let data else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let image = CGImageSourceCreateWithData(data as CFData, nil).flatMap {
                CGImageSourceCreateThumbnailAtIndex($0, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 384,
                ] as CFDictionary)
            }
            DispatchQueue.main.async {
                guard let self, self.generation == token, let image else { return }
                self.artView.image = NSImage(cgImage: image, size: NSSize(width: 96, height: 96))
                self.artView.isHidden = false
                self.needsLayout = true
            }
        }
    }

    private func loadWaveform(_ url: URL, token: Int) {
        waveformLoader?.cancel()
        waveformView.waveform = nil
        let started = Date()
        waveformLoader = WaveformLoader.load(url, progress: { [weak self] partial in
            guard let self, self.generation == token else { return }
            self.waveformView.waveform = partial
        }, completion: { [weak self] waveform in
            guard let self, self.generation == token else { return }
            self.waveformLoader = nil
            self.waveformView.waveform = waveform
            AgentMediaLoader.log("audio waveform \(url.lastPathComponent) \(waveform == nil ? "failed" : "ready") in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
        })
    }

    private func showError() {
        guard let url else { return }
        detachItem()
        waveformLoader?.cancel()
        waveformLoader = nil
        details = nil
        failed = true
        header.isHidden = true
        waveformView.isHidden = true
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
        editorGlass.isHidden = !(VideoEditorLauncher.isAvailable && details != nil && !failed)
        needsLayout = true
    }

    /// The status line's text, once the file's details have loaded.
    func status(name: String) -> String? { details?.status(name: name) }

    /// What the assistant is told about the file and the player.
    var agentSummary: String? {
        guard let details else { return nil }
        return details.agentSummary(position: currentTime, playing: isPlaying, rate: Self.preferredRate, loops: loops)
    }

    // MARK: Playback

    var currentTime: Double {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }

    var isPlaying: Bool { player.rate != 0 }

    var rate: Float { Self.preferredRate }

    private func tick(_ time: Double) {
        guard let details, time.isFinite else { return }
        var seconds = time
        // While dragging, the time shown is where the pointer is.
        if scrubber.isScrubbing || waveformView.isScrubbing { seconds = chaser.target?.seconds ?? seconds }
        if !scrubber.isScrubbing { scrubber.position = seconds }
        if !waveformView.isScrubbing { waveformView.position = seconds }
        timeLabel.stringValue = seconds >= details.duration - 0.05
            ? MediaThumbnail.format(details.duration) : MediaThumbnail.format(seconds, rounding: .down)
    }

    private var atEnd: Bool {
        guard let details else { return false }
        return currentTime >= details.duration - 0.05
    }

    @objc func togglePlay() {
        guard player.currentItem != nil, details != nil else { NSSound.beep(); return }
        if isPlaying {
            player.pause()
        } else {
            if atEnd { player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) }
            player.playImmediately(atRate: Self.preferredRate)
        }
    }

    /// Jumps to `seconds` (clamped to the file).
    func seek(to seconds: Double) {
        guard let details else { NSSound.beep(); return }
        let target = max(0, min(details.duration, seconds))
        scrubber.position = target
        waveformView.position = target
        chaser.chase(CMTime(seconds: target, preferredTimescale: 48_000), exact: true)
        tick(target)
    }

    /// ←/→: back or ahead by `seconds`, keeping playing if it was.
    func skip(_ seconds: Double) {
        seek(to: (chaser.target?.seconds ?? currentTime) + seconds)
    }

    private func playedToEnd() {
        guard loops else { return }
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            guard finished else { return }
            DispatchQueue.main.async { self?.player.playImmediately(atRate: Self.preferredRate) }
        }
    }

    private func playStateChanged() {
        let playing = player.timeControlStatus != .paused
        playButton.image = NSImage(systemSymbolName: playing ? "pause.fill" : "play.fill", accessibilityDescription: playing ? "Pause" : "Play")
        playButton.toolTip = playing ? "Pause (Space)" : "Play (Space)"
        updateRateButton()
    }

    /// J/L: play backward/forward, faster with each press (1×, 2×, 4×, 8×);
    /// K stops. As in the video player.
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
        updateRateButton()
    }

    /// Sets the playback speed (0.5×–2×), keeping the pitch.
    func setRate(_ rate: Float) {
        Self.preferredRate = rate
        player.defaultRate = rate
        if isPlaying { player.rate = rate }
        updateRateButton()
    }

    @objc private func showRateMenu() {
        let menu = NSMenu()
        for rate in Self.rates {
            let item = NSMenuItem(title: Self.rateText(rate), action: #selector(chooseRate(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = rate
            item.state = rate == Self.preferredRate ? .on : .off
            menu.addItem(item)
        }
        menu.popUp(positioning: menu.items.first { $0.state == .on }, at: NSPoint(x: 0, y: rateButton.bounds.height), in: rateButton)
    }

    @objc private func chooseRate(_ sender: NSMenuItem) {
        guard let rate = sender.representedObject as? Float else { return }
        setRate(rate)
    }

    static func rateText(_ rate: Float) -> String {
        let magnitude = abs(rate)
        let text = magnitude == magnitude.rounded() ? "\(Int(magnitude))×" : String(format: "%g×", magnitude)
        return (rate < 0 ? "◀︎ " : "") + text
    }

    private func updateRateButton() {
        // While shuttling, the shuttle speed; otherwise the chosen speed.
        let shown = player.rate != 0 && player.rate != Self.preferredRate ? player.rate : Self.preferredRate
        let changed = shown != 1
        rateButton.attributedTitle = NSAttributedString(string: Self.rateText(shown), attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: changed ? .semibold : .medium),
            .foregroundColor: changed ? Theme.foreground : Theme.foreground.withAlphaComponent(0.6),
        ])
    }

    // MARK: Scrubbing

    /// Dragging through the waveform or the timeline seeks as it goes; if
    /// the file is playing it keeps playing, so you hear where you are.
    private func scrub(to seconds: Double, exact: Bool) {
        chaser.chase(CMTime(seconds: seconds, preferredTimescale: 48_000), exact: exact)
        tick(seconds)
    }

    // MARK: Volume and loop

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
    }

    @objc func toggleMute() {
        player.isMuted.toggle()
        saveVolume()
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
    }

    private func updateLoopButton() {
        loopButton.contentTintColor = loops ? NSColor.controlAccentColor : Theme.foreground.withAlphaComponent(0.45)
        loopButton.toolTip = loops ? "Loop: On" : "Loop: Off"
    }

    // MARK: Events

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
    }

    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option])
        guard flags.isEmpty, details != nil else { super.keyDown(with: event); return }
        let fine = event.modifierFlags.contains(.shift)
        switch event.keyCode {
        case 49: togglePlay()
        case 123: skip(fine ? -1 : -5)
        case 124: skip(fine ? 1 : 5)
        case 126: nudgeVolume(0.1)
        case 125: nudgeVolume(-0.1)
        case 115: seek(to: 0) // Home
        default:
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "j": shuttle(-1)
            case "k": player.pause()
            case "l": shuttle(1)
            case "m": toggleMute()
            default: super.keyDown(with: event)
            }
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let url else { return nil }
        let menu = NSMenu()
        if VideoEditorLauncher.isAvailable, details != nil {
            let item = NSMenuItem(title: "Open in Editor", action: #selector(openInEditor), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
            menu.addItem(.separator())
        }
        ImageClipboard.menuItems(for: url).forEach(menu.addItem)
        return menu.items.isEmpty ? nil : menu
    }
}
