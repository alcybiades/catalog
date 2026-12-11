import AppKit
import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Owned by a visible cell/viewer. Cancellation also removes its completion,
/// so a long scroll never leaves a queue of requests retaining old cells.
final class ImageRequest {
    private(set) var isCancelled = false
    fileprivate var onCancel: (() -> Void)?
    func cancel() {
        precondition(Thread.isMainThread)
        guard !isCancelled else { return }
        isCancelled = true
        onCancel?()
        onCancel = nil
    }
}

private final class ThumbnailMemoryCache {
    private struct Entry { let image: CGImage; let cost: Int; var access: UInt64 }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private var bytes = 0
    let limit: Int
    init(limit: Int) { self.limit = limit }
    var byteCount: Int { lock.lock(); defer { lock.unlock() }; return bytes }
    func image(for key: String) -> CGImage? {
        lock.lock(); defer { lock.unlock() }
        guard var entry = entries[key] else { return nil }
        clock &+= 1; entry.access = clock; entries[key] = entry
        return entry.image
    }
    func insert(_ image: CGImage, for key: String) {
        let cost = image.bytesPerRow * image.height
        guard cost <= limit else { return }
        lock.lock(); defer { lock.unlock() }
        if let old = entries.removeValue(forKey: key) { bytes -= old.cost }
        while bytes + cost > limit, let oldest = entries.min(by: { $0.value.access < $1.value.access }) {
            bytes -= oldest.value.cost; entries.removeValue(forKey: oldest.key)
        }
        clock &+= 1
        entries[key] = Entry(image: image, cost: cost, access: clock); bytes += cost
    }
    func removeAll() { lock.lock(); entries.removeAll(); bytes = 0; lock.unlock() }
}

/// Lossless thumbnail files only. Access and eviction run off the main thread;
/// build the directory index once rather than rescanning it on every scroll.
private final class ThumbnailDiskCache {
    private struct Entry { let bytes: Int; var access: Date }
    private let queue = DispatchQueue(label: "Catalog.thumbnail-disk", qos: .utility)
    private let directory: URL
    private let limit: Int
    private var entries: [String: Entry] = [:]
    private var bytes = 0
    private var indexed = false
    init(directory: URL, limit: Int) { self.directory = directory; self.limit = limit }
    private func index() {
        guard !indexed else { return }
        indexed = true
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let urls = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey])) ?? []
        for url in urls where url.pathExtension == "png" && url.deletingPathExtension().lastPathComponent.count == 64 {
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]), let size = values.fileSize else { continue }
            entries[url.lastPathComponent] = Entry(bytes: size, access: values.contentModificationDate ?? .distantPast)
            bytes += size
        }
        evict(to: limit)
    }
    private func evict(to target: Int) {
        while bytes > target, let oldest = entries.min(by: { $0.value.access < $1.value.access }) {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(oldest.key))
            bytes -= oldest.value.bytes; entries.removeValue(forKey: oldest.key)
        }
    }
    func read(_ key: String) -> Data? {
        queue.sync {
            index()
            let name = key + ".png"
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return nil }
            let now = Date()
            entries[name]?.access = now
            try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: directory.appendingPathComponent(name).path)
            return data
        }
    }
    func write(_ data: Data, key: String) {
        guard data.count <= limit else { return }
        queue.sync {
            index()
            let name = key + ".png"
            if let old = entries.removeValue(forKey: name) { bytes -= old.bytes }
            evict(to: limit - data.count)
            if (try? data.write(to: directory.appendingPathComponent(name), options: .atomic)) != nil {
                entries[name] = Entry(bytes: data.count, access: Date()); bytes += data.count
            }
        }
    }
}

/// Separate budgets and queues: opening an original never waits behind browser
/// thumbnails, and original pixels never enter either thumbnail cache.
final class ImageLoader {
    static let shared = ImageLoader()
    static let thumbnailMemoryLimit = 64 * 1024 * 1024
    static let thumbnailDiskLimit = 256 * 1024 * 1024
    private let memory: ThumbnailMemoryCache
    private let disk: ThumbnailDiskCache
    private let thumbnails = OperationQueue()
    private let originals = OperationQueue()
    private var flights: [String: Flight] = [:] // main-thread confined
    private var pressure: DispatchSourceMemoryPressure?
    struct Statistics {
        var memoryHits = 0
        var diskHits = 0
        var thumbnailDecodes = 0
        var originalDecodes = 0
    }
    private let statisticsLock = NSLock()
    private var counts = Statistics()
    var statistics: Statistics {
        statisticsLock.lock(); defer { statisticsLock.unlock() }; return counts
    }
    private func record(_ update: (inout Statistics) -> Void) {
        statisticsLock.lock(); update(&counts); statisticsLock.unlock()
    }
    private final class Flight {
        let id = UUID()
        let operation = BlockOperation()
        var subscribers: [UUID: (ImageRequest, (CGImage?) -> Void)] = [:]
    }
    var cachedThumbnailBytes: Int { memory.byteCount }
    var pendingThumbnailCount: Int { flights.count }

    init(cacheDirectory: URL? = nil, memoryLimit: Int = ImageLoader.thumbnailMemoryLimit,
         diskLimit: Int = ImageLoader.thumbnailDiskLimit) {
        memory = ThumbnailMemoryCache(limit: memoryLimit)
        let directory = cacheDirectory ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.grant.catalog/Thumbnails-v1", isDirectory: true)
        disk = ThumbnailDiskCache(directory: directory, limit: diskLimit)
        thumbnails.name = "Catalog.thumbnails"; thumbnails.maxConcurrentOperationCount = 2; thumbnails.qualityOfService = .userInitiated
        originals.name = "Catalog.originals"; originals.maxConcurrentOperationCount = 1; originals.qualityOfService = .userInitiated
        pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .global(qos: .utility))
        pressure?.setEventHandler { [weak self] in self?.memory.removeAll() }
        pressure?.resume()
    }
    deinit { pressure?.cancel(); thumbnails.cancelAllOperations(); originals.cancelAllOperations() }

    /// Bucket pixel sizes to reuse previews across displays with the same scale.
    static func thumbnailPixels(points: CGFloat, scale: CGFloat) -> Int {
        min(768, max(128, Int(ceil(points * scale / 128)) * 128))
    }

    @discardableResult
    func thumbnail(_ url: URL, pixels: Int, completion: @escaping (CGImage?) -> Void) -> ImageRequest {
        precondition(Thread.isMainThread)
        let request = ImageRequest()
        let pixels = min(768, max(128, pixels))
        // URL normalization and filesystem metadata belong to versionKey on
        // the worker. The in-flight key only needs a cheap request identity.
        let key = url.absoluteString + "#\(pixels)"
        let subscriber = UUID()
        let flight = flights[key] ?? Flight()
        flight.subscribers[subscriber] = (request, completion)
        request.onCancel = { [weak self, weak flight] in
            guard let self, let flight else { return }
            flight.subscribers.removeValue(forKey: subscriber)
            if flight.subscribers.isEmpty {
                flight.operation.cancel()
                if self.flights[key]?.id == flight.id { self.flights.removeValue(forKey: key) }
            }
        }
        if flights[key] != nil { return request }
        flights[key] = flight
        let id = flight.id
        let operation = flight.operation
        operation.addExecutionBlock { [weak self, weak operation] in
            guard let self, operation?.isCancelled == false else { return }
            let image: CGImage? = autoreleasepool {
                precondition(!Thread.isMainThread)
                guard let version = Self.versionKey(url, pixels: pixels) else { return nil }
                if let cached = self.memory.image(for: version) { self.record { $0.memoryHits += 1 }; return cached }
                if let data = self.disk.read(version), let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
                   let cached = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                   max(cached.width, cached.height) <= pixels {
                    self.record { $0.diskHits += 1 }
                    self.memory.insert(cached, for: version); return cached
                }
                guard operation?.isCancelled == false,
                      let image = PDFThumbnail.isPDF(url) ? PDFThumbnail.render(url, pixels: pixels)
                        : ModelThumbnail.handles(url) ? ModelThumbnail.render(url, pixels: pixels)
                        : DocumentThumbnail.handles(url) ? DocumentThumbnail.render(url, pixels: pixels)
                        : MediaThumbnail.isMedia(url)
                        ? MediaThumbnail.render(url, pixels: pixels, isCancelled: { operation?.isCancelled != false })
                        : CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary)
                            .flatMap({ Self.decode($0, pixels: pixels) }),
                      operation?.isCancelled == false else { return nil }
                self.record { $0.thumbnailDecodes += 1 }
                self.memory.insert(image, for: version)
                if let data = Self.png(image), operation?.isCancelled == false { self.disk.write(data, key: version) }
                return image
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, let completed = self.flights[key], completed.id == id else { return }
                self.flights.removeValue(forKey: key)
                for (request, completion) in completed.subscribers.values where !request.isCancelled {
                    request.onCancel = nil; completion(image)
                }
            }
        }
        thumbnails.addOperation(operation)
        return request
    }

    @discardableResult
    func original(_ url: URL, completion: @escaping (NSImage?) -> Void) -> ImageRequest {
        precondition(Thread.isMainThread)
        let request = ImageRequest()
        let operation = BlockOperation()
        request.onCancel = { [weak operation] in operation?.cancel() }
        operation.addExecutionBlock { [weak self, weak operation] in
            guard operation?.isCancelled == false else { return }
            self?.record { $0.originalDecodes += 1 }
            let image: CGImage? = autoreleasepool {
                precondition(!Thread.isMainThread)
                guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
                      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = properties[kCGImagePropertyPixelWidth] as? Int,
                      let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
                let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
                if orientation == 1 {
                    return CGImageSourceCreateImageAtIndex(source, 0, [
                        kCGImageSourceShouldCacheImmediately: true,
                        kCGImageSourceShouldAllowFloat: true,
                    ] as CFDictionary)
                }
                // Apply EXIF orientation at the full source dimensions.
                // No 2,800px limit, lossy re-encoding, or original disk cache.
                return Self.decode(source, pixels: max(width, height))
            }
            guard operation?.isCancelled == false else { return }
            DispatchQueue.main.async {
                guard !request.isCancelled else { return }
                request.onCancel = nil
                completion(image.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) })
            }
        }
        originals.addOperation(operation)
        return request
    }

    private static func decode(_ source: CGImageSource, pixels: Int) -> CGImage? {
        CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
            kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }
    private static func versionKey(_ url: URL, pixels: Int) -> String? {
        // Fresh metadata, off the main thread; NSURL resource caches can retain
        // an old modification date after another app edits the file.
        guard let values = try? FileManager.default.attributesOfItem(atPath: url.path) else { return nil }
        let modified = (values[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (values[.size] as? NSNumber)?.uint64Value ?? 0
        let value = "v1|\(url.standardizedFileURL.path)|\(modified)|\(size)|\(pixels)"
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    private static func png(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}

/// A PDF's first page as a picture: the thumbnail pipeline's decoder for
/// PDFs (browser tiles, note embeds, the assistant's transcript). Runs off
/// the main thread; CoreGraphics parses only the page it draws.
enum PDFThumbnail {
    static func isPDF(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if ext == "pdf" { return true }
        return !ext.isEmpty && UTType(filenameExtension: ext)?.conforms(to: .pdf) == true
    }

    /// Opens the document, unlocking one that only has an owner password
    /// (which restricts permissions, not reading). Nil when it can't be
    /// read: corrupt, empty, or locked with a password.
    static func document(_ url: URL) -> CGPDFDocument? {
        guard let document = CGPDFDocument(url as CFURL) else { return nil }
        if document.isEncrypted, !document.isUnlocked, !document.unlockWithPassword("") { return nil }
        return document.numberOfPages > 0 ? document : nil
    }

    /// Pages in the file; nil when it can't be read.
    static func pageCount(_ url: URL) -> Int? { document(url)?.numberOfPages }

    /// The first page, its longer side `pixels` long, on white (pages are
    /// often transparent) with a hairline edge, so a white page still
    /// reads as a page on a light background.
    static func render(_ url: URL, pixels: Int) -> CGImage? {
        guard let page = document(url)?.page(at: 1) else { return nil }
        return render(page, pixels: pixels)
    }

    static func render(_ page: CGPDFPage, pixels: Int) -> CGImage? {
        let box = page.getBoxRect(.cropBox)
        let quarterTurns = (((Int(page.rotationAngle) % 360) + 360) % 360) / 90
        let size = quarterTurns % 2 == 1 ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 0, size.height > 0 else { return nil }
        let scale = CGFloat(max(1, pixels)) / max(size.width, size.height)
        let width = max(1, Int((size.width * scale).rounded())), height = max(1, Int((size.height * scale).rounded()))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.saveGState()
        context.scaleBy(x: CGFloat(width) / size.width, y: CGFloat(height) / size.height)
        // The target is the (rotated) box's own size, so this only turns
        // and moves the page; the scale above sizes it.
        context.concatenate(page.getDrawingTransform(.cropBox, rect: CGRect(origin: .zero, size: size),
                                                     rotate: 0, preserveAspectRatio: true))
        context.clip(to: box)
        context.drawPDFPage(page)
        context.restoreGState()
        let line = max(1, CGFloat(min(width, height)) / 400)
        context.setStrokeColor(CGColor(gray: 0, alpha: 0.16))
        context.setLineWidth(line)
        context.stroke(CGRect(x: 0, y: 0, width: width, height: height).insetBy(dx: line / 2, dy: line / 2))
        return context.makeImage()
    }
}

/// Videos and audio files in the thumbnail pipeline (browser tiles, note
/// embeds): a video's poster frame, taken a little way in so a fade from
/// black doesn't make a black tile, and for audio the file's artwork or a
/// drawn waveform. Everything here blocks its (worker) thread; nothing runs
/// on the main thread but `loadDuration`'s completion.
enum MediaThumbnail {
    /// The types AVFoundation opens, so a movie type it can't play (WebM,
    /// say) still hands off to the system as before.
    private static let playable = Set(AVURLAsset.audiovisualTypes().map(\.rawValue))

    private static func type(_ url: URL) -> UTType? {
        let ext = url.pathExtension
        return ext.isEmpty ? nil : UTType(filenameExtension: ext)
    }

    /// A movie AVFoundation can open: mov, mp4, m4v, 3gp, mpg, mts, …
    static func isVideo(_ url: URL) -> Bool {
        guard let type = type(url), type.conforms(to: .movie) || type.conforms(to: .video) else { return false }
        return playable.contains(type.identifier)
    }

    /// Sound only: m4a, mp3, wav, aiff, caf, flac, …
    static func isAudio(_ url: URL) -> Bool {
        guard let type = type(url), type.conforms(to: .audio), !type.conforms(to: .movie) else { return false }
        return playable.contains(type.identifier)
    }

    static func isMedia(_ url: URL) -> Bool { isVideo(url) || isAudio(url) }

    /// A video's poster frame, or an audio file's artwork or waveform, its
    /// longer side at most `pixels`.
    static func render(_ url: URL, pixels: Int, isCancelled: () -> Bool = { false }) -> CGImage? {
        isAudio(url) ? audioPicture(url, pixels: pixels, isCancelled: isCancelled) : poster(url, pixels: pixels, isCancelled: isCancelled)
    }

    // MARK: Video

    /// Where to look for a poster: a little way in (fades from black are
    /// common), then further in if that frame is nearly black.
    static func posterTimes(duration: Double) -> [Double] {
        guard duration.isFinite, duration > 0 else { return [0] }
        let first = min(max(0.5, duration * 0.1), 3, duration / 2)
        let second = min(duration * 0.4, 20)
        return second > first + 0.1 ? [first, second] : [first]
    }

    static func poster(_ url: URL, pixels: Int, isCancelled: () -> Bool = { false }) -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let duration = blocking({ try await asset.load(.duration) }),
              blocking({ try await asset.loadTracks(withMediaType: .video).isEmpty }) == false else { return nil }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixels, height: pixels)
        // A keyframe nearby will do: posters need speed, not exactness.
        let tolerance = CMTime(seconds: 0.3, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        var best: (image: CGImage, light: Double)?
        for seconds in posterTimes(duration: duration.seconds) {
            guard !isCancelled() else { return nil }
            let time = CMTime(seconds: seconds, preferredTimescale: 600)
            guard let image = blocking({ try await generator.image(at: time).image }) else { continue }
            let light = brightness(image)
            if best == nil || light > best!.light { best = (image, light) }
            if light > 0.08 { break }
        }
        return best?.image
    }

    /// Mean luminance, 0–1, from an 8×8 reduction.
    static func brightness(_ image: CGImage) -> Double {
        var pixels = [UInt8](repeating: 0, count: 8 * 8 * 4)
        let drawn: Bool = pixels.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
                                          space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: 8, height: 8))
            return true
        }
        guard drawn else { return 1 }
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            total += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])
        }
        return total / 64 / 255
    }

    // MARK: Audio

    /// The file's cover art, else its waveform on a tile.
    static func audioPicture(_ url: URL, pixels: Int, isCancelled: () -> Bool = { false }) -> CGImage? {
        if let art = artwork(url, pixels: pixels) { return art }
        guard !isCancelled(), let peaks = MediaWaveform.peaks(url, count: 28, isCancelled: isCancelled) else { return nil }
        return waveformTile(peaks, pixels: pixels)
    }

    static func artwork(_ url: URL, pixels: Int) -> CGImage? {
        let asset = AVURLAsset(url: url)
        guard let metadata = blocking({ try await asset.load(.commonMetadata) }),
              let item = AVMetadataItem.metadataItems(from: metadata, filteredByIdentifier: .commonIdentifierArtwork).first,
              let loaded = blocking({ try await item.load(.dataValue) }), let data = loaded,
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: pixels,
        ] as CFDictionary)
    }

    /// Bars on a slate tile, readable on light and dark themes alike (the
    /// cache holds one picture for every theme).
    static func waveformTile(_ peaks: [Float], pixels: Int) -> CGImage? {
        let width = max(16, pixels), height = max(12, pixels * 3 / 4)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let bounds = CGRect(x: 0, y: 0, width: width, height: height)
        let radius = CGFloat(width) * 0.06
        context.addPath(CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil))
        context.clip()
        let colors = [CGColor(srgbRed: 0.33, green: 0.37, blue: 0.52, alpha: 1), CGColor(srgbRed: 0.18, green: 0.20, blue: 0.30, alpha: 1)]
        if let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: [0, 1]) {
            context.drawLinearGradient(gradient, start: CGPoint(x: 0, y: bounds.maxY), end: .zero, options: [])
        }
        let area = bounds.insetBy(dx: CGFloat(width) * 0.12, dy: CGFloat(height) * 0.2)
        let step = area.width / CGFloat(max(1, peaks.count))
        let bar = max(1, step * 0.55)
        context.setFillColor(CGColor(gray: 1, alpha: 0.9))
        for (index, peak) in peaks.enumerated() {
            let h = max(bar, area.height * CGFloat(max(0.04, min(1, peak))))
            let rect = CGRect(x: area.minX + CGFloat(index) * step + (step - bar) / 2, y: area.midY - h / 2, width: bar, height: h)
            context.addPath(CGPath(roundedRect: rect, cornerWidth: bar / 2, cornerHeight: bar / 2, transform: nil))
        }
        context.fillPath()
        return context.makeImage()
    }

    // MARK: Duration

    /// The file's length in seconds; nil when it can't be read.
    static func duration(_ url: URL) -> Double? {
        let asset = AVURLAsset(url: url)
        guard let duration = blocking({ try await asset.load(.duration) }), duration.isNumeric, duration.seconds > 0 else { return nil }
        return duration.seconds
    }

    private static var durations: [String: Double] = [:] // main-thread confined
    /// Reads the duration off the main thread, once per file version, and
    /// delivers it on the main thread.
    static func loadDuration(_ url: URL, completion: @escaping (Double?) -> Void) {
        precondition(Thread.isMainThread)
        let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        let key = "\(url.standardizedFileURL.path)|\(modified?.timeIntervalSince1970 ?? 0)"
        if let known = durations[key] { completion(known); return }
        DispatchQueue.global(qos: .utility).async {
            let seconds = duration(url)
            DispatchQueue.main.async {
                if let seconds { durations[key] = seconds }
                completion(seconds)
            }
        }
    }

    /// "0:07", "4:05", "1:02:03". Durations round to the nearest second;
    /// a playhead passes `.down`.
    static func format(_ seconds: Double, rounding: FloatingPointRoundingRule = .toNearestOrAwayFromZero) -> String {
        guard seconds.isFinite, seconds > 0 else { return "0:00" }
        let total = Int(seconds.rounded(rounding))
        let hours = total / 3600, minutes = (total % 3600) / 60, secs = total % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, secs) : String(format: "%d:%02d", minutes, secs)
    }

    // MARK: Helpers

    private final class Box<T>: @unchecked Sendable { var value: T? }

    /// Runs an async AVFoundation load and waits for it: for worker threads
    /// only (the thumbnail queue), never the main thread.
    static func blocking<T>(_ work: @escaping @Sendable () async throws -> T) -> T? {
        precondition(!Thread.isMainThread)
        let box = Box<T>()
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            box.value = try? await work()
            done.signal()
        }
        done.wait()
        return box.value
    }
}

/// An audio track's loudness over time, for waveforms: `count` levels (RMS),
/// 0–1, scaled so the loudest is 1. Decodes the whole track (mono, at a low
/// rate), so call it off the main thread.
enum MediaWaveform {
    static func peaks(_ url: URL, count: Int, isCancelled: () -> Bool = { false }) -> [Float]? {
        guard count > 0 else { return nil }
        let asset = AVURLAsset(url: url)
        guard let found = MediaThumbnail.blocking({ try await asset.loadTracks(withMediaType: .audio).first }), let track = found,
              let duration = MediaThumbnail.blocking({ try await asset.load(.duration) }), duration.seconds > 0,
              let reader = try? AVAssetReader(asset: asset) else { return nil }
        let rate = 8000.0 // AVAssetReader's lowest
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
            AVNumberOfChannelsKey: 1,
            AVSampleRateKey: rate,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        let perBucket = max(1, Int(duration.seconds * rate) / count)
        // Loudness per bucket as RMS: a peak would be near the top for any
        // sustained sound, so every bar would look the same.
        var squares = [Double](repeating: 0, count: count)
        var counts = [Int](repeating: 0, count: count)
        var sampleIndex = 0
        while let buffer = output.copyNextSampleBuffer() {
            if isCancelled() { reader.cancelReading(); return nil }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length >= 2 else { continue }
            var samples = [Int16](repeating: 0, count: length / 2)
            let status = samples.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: bytes.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            for sample in samples {
                let bucket = min(count - 1, sampleIndex / perBucket)
                let level = Double(sample) / Double(Int16.max)
                squares[bucket] += level * level
                counts[bucket] += 1
                sampleIndex += 1
            }
        }
        guard reader.status == .completed, sampleIndex > 0 else { return nil }
        let peaks = zip(squares, counts).map { $1 > 0 ? Float(($0 / Double($1)).squareRoot()) : 0 }
        let loudest = peaks.max() ?? 0
        return loudest > 0 ? peaks.map { $0 / loudest } : peaks
    }
}
