import AppKit
import QuartzCore

/// The timeline's colours for the current theme. Clips keep Resolve's
/// blue video and green audio in every theme (a little lighter on light
/// ones); the chrome follows the palette.
struct TimelineColors {
    var isDark: Bool
    var background: NSColor
    var rowEven: NSColor
    var rowOdd: NSColor
    var rowLocked: NSColor
    var header: NSColor
    var headerTargeted: NSColor
    var ruler: NSColor
    var hairline: NSColor
    var text: NSColor
    var secondaryText: NSColor
    var tick: NSColor
    var videoClip: NSColor
    var videoBar: NSColor
    var audioClip: NSColor
    var audioBar: NSColor
    var clipText: NSColor
    var waveform: NSColor
    var selection: NSColor
    var playhead: NSColor
    var snap: NSColor
    var transition: NSColor
    var transitionText: NSColor
    var offline: NSColor
    var marquee: NSColor
    var accent: NSColor

    static var current: TimelineColors { TimelineColors(palette: Theme.palette) }

    init(palette: Palette) {
        isDark = palette.isDark
        let base = palette.background.usingColorSpace(.sRGB) ?? palette.background
        let wash = palette.wash
        // An opaque base even on glass themes: the timeline is dense and needs contrast.
        background = isDark ? base.blended(withFraction: 0.35, of: .black)! : base.blended(withFraction: 0.04, of: .black)!
        rowEven = background.blended(withFraction: isDark ? 0.035 : 0.025, of: wash)!
        rowOdd = background.blended(withFraction: isDark ? 0.06 : 0.045, of: wash)!
        rowLocked = background.blended(withFraction: isDark ? 0.1 : 0.08, of: wash)!
        header = background.blended(withFraction: isDark ? 0.07 : 0.05, of: wash)!
        headerTargeted = header.blended(withFraction: isDark ? 0.06 : 0.05, of: wash)!
        ruler = background.blended(withFraction: isDark ? 0.09 : 0.065, of: wash)!
        hairline = wash.withAlphaComponent(isDark ? 0.12 : 0.13)
        text = palette.foreground
        secondaryText = palette.foreground.withAlphaComponent(0.62)
        tick = palette.foreground.withAlphaComponent(isDark ? 0.42 : 0.45)
        videoClip = isDark ? NSColor(hex: 0x3D5F8F) : NSColor(hex: 0x6E93C6)
        videoBar = isDark ? NSColor(hex: 0x2B4569) : NSColor(hex: 0x4F74A8)
        audioClip = isDark ? NSColor(hex: 0x3B6E4C) : NSColor(hex: 0x6AA57D)
        audioBar = isDark ? NSColor(hex: 0x2A5238) : NSColor(hex: 0x4A855D)
        clipText = NSColor.white.withAlphaComponent(0.94)
        waveform = isDark ? NSColor(hex: 0x9EE0AF, alpha: 0.9) : NSColor(hex: 0xEAF8EE, alpha: 0.95)
        selection = NSColor(hex: 0xF2763A)
        playhead = NSColor(hex: 0xE8473B)
        snap = NSColor(hex: 0xF5C542)
        transition = isDark ? NSColor(hex: 0xC9CDD4, alpha: 0.9) : NSColor(hex: 0xF4F5F7, alpha: 0.92)
        transitionText = NSColor(hex: 0x1E1E1E)
        offline = NSColor(hex: 0x9C2F2A)
        marquee = NSColor(hex: 0x9AB8E8)
        accent = NSColor(hex: 0xF2763A)
    }
}

/// Layer actions are off by default; the timeline turns them on (with a
/// short duration) only to animate an edit made elsewhere.
class TimelineLayer: CALayer {
    override init() { super.init() }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }
}

/// Everything a clip layer draws, so an unchanged clip costs nothing.
struct ClipAppearance: Equatable {
    var clip: Clip
    var kind: TrackKind
    var name: String
    var media: MediaRef?
    var offline: Bool
    var selected: Bool
    var showsHandles: Bool
    var locked: Bool
    var pixelsPerFrame: Double
    var fps: FrameRate
    /// The clip's full width and the slice of it (clip-relative x) that's on screen.
    var width: Double
    var visible: Range<Double>
    /// Clip-relative x of the view's left edge (0 when the clip starts on screen): where the name pins.
    var screenLeft: Double
    var height: CGFloat
    var ghost: Bool
}

/// One clip on the timeline: a rounded body with a name bar, a filmstrip
/// (video) or waveform (audio), fades as ramps with handles, a volume line,
/// and the selected, disabled and offline looks. The layer spans only the
/// visible slice of a long clip (plus a margin); its contents are placed
/// relative to the clip's real start, so it never allocates for what's off screen.
final class TimelineClipLayer: TimelineLayer {
    var clipID: String?
    private(set) var appearance: ClipAppearance?
    /// Bumped when an image the clip uses arrives.
    var imageGeneration = -1

    // Parts are made on first use: a whole long project in view is a
    // thousand plain coloured layers, with nothing inside them.
    private lazy var bar = CALayer()
    private lazy var strip = CALayer()
    private lazy var nameLayer = CALayer()
    private lazy var linkLayer = CALayer()
    private lazy var fadeIn = CAShapeLayer()
    private lazy var fadeOut = CAShapeLayer()
    private lazy var fadeInHandle = CALayer()
    private lazy var fadeOutHandle = CALayer()
    private lazy var volumeLine = CALayer()
    private lazy var ring = CALayer()
    private var partsBuilt = false
    private var slotLayers: [CALayer] = []
    private var tileLayers: [CALayer] = []
    private var simple = false

    static let barHeight: CGFloat = 15
    /// Full re-layouts, for the sweep's log.
    @MainActor static var configureCount = 0
    static let cornerRadius: CGFloat = 4

    override init() {
        super.init()
        cornerRadius = Self.cornerRadius
        masksToBounds = true
    }

    private func buildParts() {
        guard !partsBuilt else { return }
        partsBuilt = true
        strip.masksToBounds = true
        for layer in [strip, bar, nameLayer, linkLayer, fadeIn, fadeOut, volumeLine, fadeInHandle, fadeOutHandle, ring] { addSublayer(layer) }
        nameLayer.contentsGravity = .topLeft
        linkLayer.contentsGravity = .resizeAspect
        for handle in [fadeInHandle, fadeOutHandle] {
            handle.bounds = CGRect(x: 0, y: 0, width: 8, height: 8)
            handle.cornerRadius = 1.5
            handle.borderWidth = 1
        }
        ring.cornerRadius = Self.cornerRadius
        ring.borderWidth = 0
        fadeIn.lineWidth = 1
        fadeOut.lineWidth = 1
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    /// Clears what the previous clip left before the layer is reused.
    func prepareForReuse() {
        clipID = nil
        appearance = nil
        imageGeneration = -1
        for layer in slotLayers { layer.contents = nil; layer.isHidden = true }
        for layer in tileLayers { layer.contents = nil; layer.isHidden = true }
        opacity = 1
        removeAllAnimations()
    }

    /// Lays the clip out. `left` is the layer's x within the clip (0 unless
    /// the clip starts off screen). Images come from `cache`; text from `text`.
    @MainActor func configure(_ a: ClipAppearance, left: Double, colors: TimelineColors, cache: TimelineMediaCache,
                   text: TimelineTextImages, imageGeneration generation: Int, linkImage: CGImage?, stripes: CGColor?) {
        let sameLayout = appearance == a && imageGeneration == generation
        appearance = a
        imageGeneration = generation
        if sameLayout { return }
        Self.configureCount += 1
        let size = bounds.size
        let w = size.width, h = size.height
        let tiny = a.width < 4
        let isVideo = a.kind == .video
        let fill = isVideo ? colors.videoClip : colors.audioClip
        var body = fill
        if a.selected { body = body.blended(withFraction: 0.18, of: .white)! }
        if !a.clip.enabled { body = body.blended(withFraction: 0.65, of: colors.isDark ? NSColor(white: 0.25, alpha: 1) : NSColor(white: 0.62, alpha: 1))! }
        backgroundColor = a.offline ? (stripes ?? colors.offline.cgColor) : body.cgColor
        opacity = a.ghost ? 0.55 : 1
        cornerRadius = a.width < 10 ? 1 : Self.cornerRadius
        borderWidth = tiny ? 0 : 0.5
        borderColor = NSColor.black.withAlphaComponent(colors.isDark ? 0.45 : 0.25).cgColor

        // Narrow clips (a whole long project in view) are just their colour,
        // selected ones outlined by the layer's own border: skip the rest.
        if a.width < 16 {
            if partsBuilt, !simple {
                for layer in [bar, nameLayer, linkLayer, fadeIn, fadeOut, fadeInHandle, fadeOutHandle, volumeLine, strip, ring] { layer.isHidden = true }
            }
            simple = true
            if a.selected {
                borderWidth = 1
                borderColor = colors.selection.cgColor
            }
            return
        }
        buildParts()
        if simple {
            simple = false
            for layer in [bar, strip, ring] { layer.isHidden = false }
        }

        // Selection ring, inside the body (the body clips its sublayers).
        ring.frame = CGRect(x: -left, y: 0, width: a.width, height: h)
        ring.borderWidth = a.selected ? (a.width < 8 ? 1 : 1.5) : 0
        ring.borderColor = colors.selection.cgColor
        ring.cornerRadius = cornerRadius
        let showBar = !tiny && h >= 28 && a.width >= 14
        let barH = showBar ? Self.barHeight : 0
        bar.isHidden = !showBar
        bar.frame = CGRect(x: 0, y: 0, width: w, height: barH)
        bar.backgroundColor = (a.offline ? NSColor.black.withAlphaComponent(0.35) : (isVideo ? colors.videoBar : colors.audioBar)
            .withAlphaComponent(a.clip.enabled ? 1 : 0.6)).cgColor

        // Name (and link mark), pinned to the visible left edge of the clip,
        // and kept clear of the fade handles in the bar when they show.
        let ppf = a.pixelsPerFrame
        let fadeInWidth = Double(a.clip.fadeIn) * ppf, fadeOutWidth = Double(a.clip.fadeOut) * ppf
        let handles = a.showsHandles && !a.locked && a.width >= Double(TimelineHitTesting.minWidthForHandles) && !a.ghost
        let handleInset = 5.0, handleHalf = 4.0
        let fadeInHandleX = -left + max(fadeInWidth, handleInset), fadeOutHandleX = -left + a.width - max(fadeOutWidth, handleInset)
        let visibleLeft = max(0, a.screenLeft - left)
        var nameX = CGFloat(visibleLeft) + 5
        var nameRight = w - 4
        if handles, showBar {
            if fadeInHandleX + handleHalf > visibleLeft { nameX = max(nameX, CGFloat(fadeInHandleX + handleHalf + 3)) }
            nameRight = min(nameRight, CGFloat(fadeOutHandleX - handleHalf - 3))
        }
        if let linkImage, a.clip.linkID != nil, showBar, a.width >= 40 {
            linkLayer.isHidden = false
            linkLayer.contents = linkImage
            linkLayer.frame = CGRect(x: nameX, y: 3, width: 10, height: 9)
            linkLayer.isHidden = nameX + 10 > nameRight
            nameX += 13
        } else {
            linkLayer.isHidden = true
        }
        let label = a.offline ? "Media Offline · \(a.name)" : a.name
        if showBar, a.width >= 30, let rendered = text.image(label, size: 10, color: a.clip.enabled ? colors.clipText : colors.clipText.withAlphaComponent(0.6)) {
            nameLayer.isHidden = false
            nameLayer.contents = rendered.image
            nameLayer.contentsScale = text.scale
            nameLayer.frame = CGRect(x: nameX, y: 1.5, width: min(rendered.size.width, max(0, nameRight - nameX)), height: rendered.size.height)
        } else if !tiny, !showBar, a.width >= 30, h >= 16, let rendered = text.image(label, size: 9.5, color: colors.clipText) {
            nameLayer.isHidden = false
            nameLayer.contents = rendered.image
            nameLayer.contentsScale = text.scale
            nameLayer.frame = CGRect(x: nameX, y: max(0, (h - rendered.size.height) / 2), width: min(rendered.size.width, max(0, w - nameX - 4)), height: rendered.size.height)
        } else {
            nameLayer.isHidden = true
        }

        // Filmstrip or waveform below the bar.
        let content = CGRect(x: 0, y: barH, width: w, height: max(0, h - barH))
        strip.frame = content
        strip.opacity = a.clip.enabled ? 1 : 0.35
        var usedSlots = 0, usedTiles = 0
        if !tiny, !a.offline, content.height >= 10, let media = a.media {
            let clipSeconds = a.fps.seconds(ofFrame: a.clip.duration)
            let sourceIn = a.clip.sourceIn.seconds
            if isVideo, media.hasVideo {
                let aspect = media.size.height > 0 ? CGFloat(media.size.width) / CGFloat(media.size.height) : 16 / 9
                let thumbWidth = Double(max(8, (content.height * aspect).rounded()))
                let slots = FilmstripTiling.slots(clipWidth: a.width, thumbWidth: thumbWidth, durationSeconds: clipSeconds,
                                                  frameSeconds: 1 / a.fps.framesPerSecond, visible: a.visible)
                for slot in slots {
                    let layer = slotLayer(usedSlots)
                    usedSlots += 1
                    layer.frame = CGRect(x: slot.x - left, y: 0, width: thumbWidth, height: Double(content.height))
                    layer.contents = cache.thumbnail(media, atSeconds: sourceIn + slot.offsetSeconds)
                }
            } else if !isVideo, media.hasAudio {
                let pps = a.pixelsPerFrame * a.fps.framesPerSecond
                let level = WaveformTiling.level(forPixelsPerSecond: pps)
                let visibleSource = (sourceIn + a.visible.lowerBound / pps)..<(sourceIn + a.visible.upperBound / pps)
                let gain = CGFloat(pow(10, a.clip.volume / 20))
                let waveHeight = min(content.height, content.height * 0.92 * max(0.15, min(gain, 1.6)))
                for index in WaveformTiling.tiles(covering: visibleSource, level: level) {
                    let range = WaveformTiling.range(ofTile: index, level: level)
                    let layer = tileLayer(usedTiles)
                    usedTiles += 1
                    let x = (range.lowerBound - sourceIn) * pps - left
                    layer.frame = CGRect(x: x, y: Double((content.height - waveHeight) / 2), width: (range.upperBound - range.lowerBound) * pps,
                                         height: Double(waveHeight))
                    if let image = cache.tile(media, level: level, index: index) {
                        layer.contents = image
                        layer.contentsRect = CGRect(x: 0, y: 0, width: 1, height: 1)
                    } else {
                        // A coarser level's tile, cropped, until this one arrives.
                        var found = false
                        for coarser in stride(from: level - 1, through: level - 4, by: -1) {
                            guard let fallback = WaveformTiling.fallback(tile: index, level: level, coarser: coarser),
                                  let image = cache.cachedTile(media: media.id, level: coarser, index: fallback.index) else { continue }
                            layer.contents = image
                            layer.contentsRect = CGRect(x: fallback.x, y: 0, width: fallback.width, height: 1)
                            found = true
                            break
                        }
                        if !found { layer.contents = nil }
                    }
                }
            }
        }
        for index in usedSlots..<slotLayers.count { slotLayers[index].isHidden = true; slotLayers[index].contents = nil }
        for index in usedTiles..<tileLayers.count { tileLayers[index].isHidden = true; tileLayers[index].contents = nil }

        // Fades: a shaded ramp from silence/black up to full, with handles on top.
        let rampTop = barH, rampBottom = h
        configureRamp(fadeIn, visible: !tiny && a.clip.fadeIn > 0, from: CGPoint(x: -left, y: rampBottom),
                      to: CGPoint(x: -left + fadeInWidth, y: rampTop), corner: CGPoint(x: -left, y: rampTop), colors: colors)
        configureRamp(fadeOut, visible: !tiny && a.clip.fadeOut > 0, from: CGPoint(x: -left + a.width, y: rampBottom),
                      to: CGPoint(x: -left + a.width - fadeOutWidth, y: rampTop), corner: CGPoint(x: -left + a.width, y: rampTop), colors: colors)
        fadeInHandle.isHidden = !handles
        fadeOutHandle.isHidden = !handles
        if handles {
            fadeInHandle.position = CGPoint(x: fadeInHandleX, y: 5)
            fadeOutHandle.position = CGPoint(x: fadeOutHandleX, y: 5)
            for handle in [fadeInHandle, fadeOutHandle] {
                handle.backgroundColor = NSColor.white.cgColor
                handle.borderColor = NSColor.black.withAlphaComponent(0.5).cgColor
            }
        }

        // Volume: a thin line across the waveform (0 dB at three quarters up).
        if !isVideo, !tiny, content.height >= 16 {
            volumeLine.isHidden = false
            let normalised = min(max((a.clip.volume + 60) / 84, 0), 1)
            let y = barH + content.height * (1 - CGFloat(normalised)) * 0.98
            volumeLine.frame = CGRect(x: 0, y: y, width: w, height: 1)
            volumeLine.backgroundColor = NSColor.white.withAlphaComponent(0.55).cgColor
        } else {
            volumeLine.isHidden = true
        }
    }

    private func configureRamp(_ shape: CAShapeLayer, visible: Bool, from start: CGPoint, to end: CGPoint, corner: CGPoint, colors: TimelineColors) {
        shape.isHidden = !visible
        guard visible else { return }
        let path = CGMutablePath()
        path.move(to: start)
        path.addLine(to: end)
        path.addLine(to: corner)
        path.closeSubpath()
        shape.path = path
        shape.fillColor = NSColor.black.withAlphaComponent(0.38).cgColor
        let line = CGMutablePath()
        line.move(to: start)
        line.addLine(to: end)
        shape.strokeColor = NSColor.white.withAlphaComponent(0.85).cgColor
        // The stroke is the ramp's edge only: draw it as a second path via a sublayer-free trick.
        shape.lineDashPattern = nil
        shape.path = path
        shape.strokeStart = 0
        // Stroke just the first segment (start → end) of the closed path.
        let first = hypot(end.x - start.x, end.y - start.y)
        let total = first + hypot(corner.x - end.x, corner.y - end.y) + hypot(start.x - corner.x, start.y - corner.y)
        shape.strokeEnd = total > 0 ? first / total : 0
    }

    private func slotLayer(_ index: Int) -> CALayer {
        if index < slotLayers.count { slotLayers[index].isHidden = false; return slotLayers[index] }
        let layer = CALayer()
        layer.contentsGravity = .resizeAspectFill
        layer.masksToBounds = true
        layer.borderWidth = 0.5
        layer.borderColor = NSColor.black.withAlphaComponent(0.35).cgColor
        strip.addSublayer(layer)
        slotLayers.append(layer)
        return layer
    }

    private func tileLayer(_ index: Int) -> CALayer {
        if index < tileLayers.count { tileLayers[index].isHidden = false; return tileLayers[index] }
        let layer = CALayer()
        layer.contentsGravity = .resize
        strip.addSublayer(layer)
        tileLayers.append(layer)
        return layer
    }
}

/// A transition: a band straddling its cut, with its kind written on it
/// when there's room and a diagonal like Resolve's.
final class TimelineTransitionLayer: TimelineLayer {
    var transitionID: String?
    private let label = CALayer()
    private let diagonal = CAShapeLayer()
    private var signature: String?

    override init() {
        super.init()
        cornerRadius = 3
        borderWidth = 1
        addSublayer(diagonal)
        addSublayer(label)
        label.contentsGravity = .center
        diagonal.fillColor = nil
        diagonal.lineWidth = 1
    }
    override init(layer: Any) { super.init(layer: layer) }
    required init?(coder: NSCoder) { fatalError() }

    func prepareForReuse() {
        transitionID = nil
        signature = nil
        opacity = 1
        removeAllAnimations()
    }

    @MainActor func configure(kind: TransitionKind, duration: Int, selected: Bool, colors: TimelineColors, text: TimelineTextImages) {
        let size = bounds.size
        let key = "\(kind)|\(duration)|\(selected)|\(size.width)|\(size.height)|\(colors.isDark)"
        guard key != signature else { return }
        signature = key
        backgroundColor = colors.transition.cgColor
        borderColor = (selected ? colors.selection : NSColor.black.withAlphaComponent(0.45)).cgColor
        borderWidth = selected ? 1.5 : 1
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 2, y: size.height - 2))
        path.addLine(to: CGPoint(x: size.width - 2, y: 2))
        if kind == .dipToBlack {
            path.move(to: CGPoint(x: 2, y: 2))
            path.addLine(to: CGPoint(x: size.width / 2, y: size.height - 2))
            path.addLine(to: CGPoint(x: size.width - 2, y: 2))
        }
        diagonal.path = path
        diagonal.frame = bounds
        diagonal.strokeColor = NSColor.black.withAlphaComponent(0.35).cgColor
        let name = kind == .crossDissolve ? "Cross Dissolve" : "Dip to Black"
        if size.width >= 76, size.height >= 18, let rendered = text.image(name, size: 9.5, color: colors.transitionText, bold: true) {
            label.isHidden = false
            label.contents = rendered.image
            label.contentsScale = text.scale
            label.frame = CGRect(x: (size.width - rendered.size.width) / 2, y: (size.height - rendered.size.height) / 2,
                                 width: rendered.size.width, height: rendered.size.height)
        } else {
            label.isHidden = true
        }
    }
}
