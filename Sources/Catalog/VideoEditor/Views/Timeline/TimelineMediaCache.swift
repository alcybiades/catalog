import AppKit

/// The timeline's images: filmstrip thumbnails and waveform tiles from the
/// media library's caches, decoded off the main thread, plus rendered
/// clip-name labels. Lookups are synchronous and never block; a miss starts
/// a load (deduplicated, newest request first, a few at a time) and
/// `onLoaded` reports the media id when it lands, so the view refreshes
/// just the clips that use it.
@MainActor
final class TimelineMediaCache {
    let library: MediaLibrary
    /// Called (coalesced by the view) when an image for a media id arrives.
    var onLoaded: ((String) -> Void)?
    /// The colour waveforms are drawn in.
    var waveformColor: CGColor = NSColor.white.withAlphaComponent(0.85).cgColor { didSet { if waveformColor != oldValue { tiles.removeAll() } } }
    var backingScale: CGFloat = 2
    var sampleRate = 48_000

    /// The stored thumbnail height the filmstrip asks for (in pixels).
    static let thumbnailHeight = 96

    init(library: MediaLibrary) {
        self.library = library
    }

    // MARK: Thumbnails

    private var thumbnails: [String: [Int: CGImage]] = [:]
    private var failedMedia: Set<String> = []

    /// The thumbnail nearest `seconds` into `media`, or the nearest one
    /// already loaded while it loads; nil if none is loaded yet.
    func thumbnail(_ media: MediaRef, atSeconds seconds: Double) -> CGImage? {
        guard media.hasVideo, !failedMedia.contains(media.id) else { return nil }
        let index = media.isUnbounded ? 0 : Int((max(0, seconds) / MediaLibrary.thumbnailInterval(for: media)).rounded())
        let loaded = thumbnails[media.id]
        if let image = loaded?[index] { return image }
        enqueue(.thumbnail(media, index))
        guard let loaded, !loaded.isEmpty else { return nil }
        for distance in 1...12 {
            if let image = loaded[index - distance] ?? loaded[index + distance] { return image }
        }
        return nil
    }

    // MARK: Waveform tiles

    struct TileKey: Hashable {
        var media: String
        var level: Int
        var index: Int
    }

    private var tiles: [TileKey: CGImage] = [:]
    private var tileOrder: [TileKey] = []
    static let maxTiles = 600

    /// A waveform tile, loading it if needed.
    func tile(_ media: MediaRef, level: Int, index: Int) -> CGImage? {
        guard media.hasAudio, !failedMedia.contains(media.id) else { return nil }
        let key = TileKey(media: media.id, level: level, index: index)
        if let image = tiles[key] { return image }
        enqueue(.tile(media, level, index))
        return nil
    }

    /// A tile only if it is already loaded.
    func cachedTile(media: String, level: Int, index: Int) -> CGImage? {
        tiles[TileKey(media: media, level: level, index: index)]
    }

    // MARK: Loading

    private enum Request: Hashable {
        case thumbnail(MediaRef, Int)
        case tile(MediaRef, Int, Int)

        var key: String {
            switch self {
            case .thumbnail(let media, let index): "t|\(media.id)|\(index)"
            case .tile(let media, let level, let index): Self.tileKey(media.id, level, index)
            }
        }
        var mediaID: String {
            switch self {
            case .thumbnail(let media, _), .tile(let media, _, _): media.id
            }
        }
        static func tileKey(_ media: String, _ level: Int, _ index: Int) -> String { "w|\(media)|\(level)|\(index)" }
        static func == (a: Request, b: Request) -> Bool { a.key == b.key }
        func hash(into hasher: inout Hasher) { hasher.combine(key) }
    }

    private var queued: [Request] = []
    private var known: Set<String> = []
    private var inFlight = 0
    private static let maxInFlight = 6
    /// Requests older than this many newer ones are dropped: they were for
    /// views long scrolled past.
    private static let maxQueued = 256

    private func enqueue(_ request: Request) {
        guard !known.contains(request.key) else { return }
        known.insert(request.key)
        queued.append(request)
        if queued.count > Self.maxQueued {
            for dropped in queued.prefix(queued.count - Self.maxQueued) { known.remove(dropped.key) }
            queued.removeFirst(queued.count - Self.maxQueued)
        }
        pump()
    }

    private func pump() {
        while inFlight < Self.maxInFlight, let request = queued.popLast() {
            inFlight += 1
            let library = library, scale = backingScale, color = waveformColor, rate = sampleRate
            Task.detached(priority: .userInitiated) { [weak self] in
                let image: CGImage?
                switch request {
                case .thumbnail(let media, let index):
                    let seconds = Double(index) * MediaLibrary.thumbnailInterval(for: media)
                    let raw = try? await library.thumbnail(media, at: seconds, height: Self.thumbnailHeight)
                    image = raw.flatMap(Self.decoded)
                case .tile(let media, let level, let index):
                    image = await Self.renderTile(media, level: level, index: index, library: library, scale: scale, color: color, sampleRate: rate)
                }
                await self?.finish(request, image: image)
            }
        }
    }

    private func finish(_ request: Request, image: CGImage?) {
        inFlight -= 1
        defer { pump() }
        guard let image else {
            // Keep the key known so a failing file isn't asked for again and again.
            if case .thumbnail(let media, _) = request, thumbnails[media.id] == nil { failedMedia.insert(media.id) }
            return
        }
        switch request {
        case .thumbnail(let media, let index):
            thumbnails[media.id, default: [:]][index] = image
        case .tile(let media, let level, let index):
            let key = TileKey(media: media.id, level: level, index: index)
            tiles[key] = image
            tileOrder.append(key)
            if tileOrder.count > Self.maxTiles {
                let evicted = tileOrder.prefix(tileOrder.count - Self.maxTiles)
                for key in evicted {
                    tiles[key] = nil
                    known.remove(Request.tileKey(key.media, key.level, key.index))
                }
                tileOrder.removeFirst(evicted.count)
            }
        }
        onLoaded?(request.mediaID)
    }

    /// Forgets everything (the theme changed, or media was relinked).
    func reset() {
        tiles.removeAll()
        tileOrder.removeAll()
        known = known.filter { $0.hasPrefix("t|") }
        failedMedia.removeAll()
    }

    func forget(media id: String) {
        thumbnails[id] = nil
        failedMedia.remove(id)
        tiles = tiles.filter { $0.key.media != id }
        tileOrder.removeAll { $0.media == id }
        known = known.filter { !$0.contains("|\(id)|") }
    }

    // MARK: Off-main work

    /// Decodes a lazily-decoded image now, so Core Animation doesn't on the main thread.
    nonisolated static func decoded(_ image: CGImage) -> CGImage? {
        guard let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return image }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return context.makeImage()
    }

    /// Draws one waveform tile: the min/max envelope, mirrored about the
    /// middle, one bucket per device pixel.
    nonisolated static func renderTile(_ media: MediaRef, level: Int, index: Int, library: MediaLibrary, scale: CGFloat,
                                       color: CGColor, sampleRate: Int) async -> CGImage? {
        let range = WaveformTiling.range(ofTile: index, level: level)
        let duration = media.duration
        guard range.lowerBound < duration else { return nil }
        let covered = range.lowerBound..<min(range.upperBound, duration)
        let width = WaveformTiling.buckets(backingScale: Double(scale))
        let buckets = max(1, Int((Double(width) * (covered.upperBound - covered.lowerBound) / (range.upperBound - range.lowerBound)).rounded(.up)))
        guard let peaks = try? await library.peaks(media, range: covered, buckets: buckets, sampleRate: sampleRate), !peaks.isEmpty else { return nil }
        let height = 96
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        let middle = CGFloat(height) / 2, half = CGFloat(height) / 2 - 1
        let path = CGMutablePath()
        // Upper contour left to right, then the lower one back.
        path.move(to: CGPoint(x: 0, y: middle))
        for (x, peak) in peaks.enumerated() {
            let top = middle + max(CGFloat(peak.max), 0.004) * half
            path.addLine(to: CGPoint(x: CGFloat(x), y: top))
            path.addLine(to: CGPoint(x: CGFloat(x + 1), y: top))
        }
        for (x, peak) in peaks.enumerated().reversed() {
            let bottom = middle + min(CGFloat(peak.min), -0.004) * half
            path.addLine(to: CGPoint(x: CGFloat(x + 1), y: bottom))
            path.addLine(to: CGPoint(x: CGFloat(x), y: bottom))
        }
        path.closeSubpath()
        context.setFillColor(color)
        context.addPath(path)
        context.fillPath()
        return context.makeImage()
    }
}

/// Clip names drawn once into images, so zooming never re-renders text.
@MainActor
final class TimelineTextImages {
    struct Key: Hashable {
        var text: String
        var size: CGFloat
        var bold: Bool
        var color: UInt32
    }
    private var images: [Key: (image: CGImage, size: CGSize)] = [:]
    var scale: CGFloat = 2

    func image(_ text: String, size: CGFloat, color: NSColor, bold: Bool = false) -> (image: CGImage, size: CGSize)? {
        guard !text.isEmpty else { return nil }
        let rgb = color.usingColorSpace(.sRGB) ?? color
        let packed = UInt32(rgb.redComponent * 255) << 24 | UInt32(rgb.greenComponent * 255) << 16
            | UInt32(rgb.blueComponent * 255) << 8 | UInt32(rgb.alphaComponent * 255)
        let key = Key(text: text, size: size, bold: bold, color: packed)
        if let cached = images[key] { return cached }
        let font = NSFont.systemFont(ofSize: size, weight: bold ? .semibold : .medium)
        let attributed = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color])
        let bounds = attributed.size()
        let pointSize = CGSize(width: min(ceil(bounds.width) + 1, 2000), height: ceil(bounds.height))
        let pixels = CGSize(width: pointSize.width * scale, height: pointSize.height * scale)
        guard pixels.width >= 1, pixels.height >= 1,
              let context = CGContext(data: nil, width: Int(pixels.width), height: Int(pixels.height), bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) else { return nil }
        context.scaleBy(x: scale, y: scale)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        attributed.draw(at: .zero)
        NSGraphicsContext.restoreGraphicsState()
        guard let image = context.makeImage() else { return nil }
        if images.count > 2000 { images.removeAll() }
        images[key] = (image, pointSize)
        return (image, pointSize)
    }

    func reset() { images.removeAll() }
}
