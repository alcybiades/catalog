import AVFoundation
import CoreGraphics
import CryptoKit
import ImageIO
import UniformTypeIdentifiers

/// Why media can't be used.
enum MediaError: Error, LocalizedError, Equatable {
    /// The file is missing (moved, renamed, or on an unmounted drive).
    case offline(path: String)
    case unsupported(path: String, reason: String)
    case noVideo(path: String)
    case noAudio(path: String)

    var errorDescription: String? {
        switch self {
        case .offline(let path): "\((path as NSString).lastPathComponent) is offline: no file at \(path)"
        case .unsupported(let path, let reason): "\((path as NSString).lastPathComponent) can't be used: \(reason)"
        case .noVideo(let path): "\((path as NSString).lastPathComponent) has no picture"
        case .noAudio(let path): "\((path as NSString).lastPathComponent) has no sound"
        }
    }
}

/// A media file opened for composition, its tracks loaded so that
/// `CompositionBuilder` can use it synchronously. Stills arrive as the
/// one-frame movie made for them.
struct LoadedMedia: @unchecked Sendable {
    // AVAsset is Sendable; its tracks are immutable once loaded, which is
    // all the builder reads, so sharing them across tasks is safe.
    let mediaID: String
    let asset: AVAsset
    let videoTrack: AVAssetTrack?
    let audioTrack: AVAssetTrack?
    /// The video track's stored (unrotated) size.
    let naturalSize: CGSize
    /// How the file says to orient its frames (portrait phone video is rotated).
    let preferredTransform: CGAffineTransform
    /// The video's time range in the file (where its frames are).
    let videoTimeRange: CMTimeRange
    let audioTimeRange: CMTimeRange
    /// A still's generated movie: one frame held for `videoTimeRange`,
    /// stretched to each clip's length.
    let isStill: Bool
}

/// Opens media files, probes them into `MediaRef`s, and keeps three caches
/// per file under `cacheDirectory/<content key>/`, generated in the
/// background and reused across launches:
///
/// - **thumbnails**: small JPEGs at fixed intervals, for the pool and filmstrips;
/// - **peaks**: a min/max pyramid of the audio, for waveforms at any zoom;
/// - **scrub audio**: decoded PCM (stereo, 16-bit, project rate), memory-mapped.
///
/// The content key is the file's identity (device and inode) plus its size
/// and modification date, so a renamed file keeps its caches and an edited
/// one gets new ones. Heavy work runs in detached tasks; the actor only
/// keeps books, so a waveform never waits behind a thumbnail. Requests for
/// the same artifact share one generation, which is cancelled when every
/// task waiting on it is.
actor MediaLibrary {
    static let shared = MediaLibrary()

    nonisolated let cacheDirectory: URL

    /// Caches/com.grant.catalog/Media-v1, or a per-run folder in test mode.
    static var defaultCacheDirectory: URL {
        if AppState.isTesting { return AppState.supportDirectory.appendingPathComponent("Caches/Media", isDirectory: true) }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.grant.catalog/Media-v1", isDirectory: true)
    }

    init(cacheDirectory: URL = MediaLibrary.defaultCacheDirectory) {
        self.cacheDirectory = cacheDirectory
    }

    private var loaded: [String: LoadedMedia] = [:]
    private let thumbnails = NSCache<NSString, CGImage>()
    private var flights: [String: Flight] = [:]
    private struct Flight {
        let id: UUID
        let task: Task<any Sendable, Error>
        var waiters: Set<UUID>
    }

    // MARK: Probing and loading

    /// Reads what the pool needs to know about a file. The ref gets a new id.
    static func probe(_ url: URL) async throws -> MediaRef {
        let path = url.standardizedFileURL.path
        guard FileManager.default.fileExists(atPath: path) else { throw MediaError.offline(path: path) }
        if let type = UTType(filenameExtension: url.pathExtension), type.conforms(to: .image) {
            guard let size = StillImage.size(of: url) else { throw MediaError.unsupported(path: path, reason: "not a readable image") }
            return MediaRef(path: path, kind: .image, size: size, hasVideo: true, hasAudio: false)
        }
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let duration: CMTime
        let video: AVAssetTrack?, audio: AVAssetTrack?
        do {
            duration = try await asset.load(.duration)
            video = try await asset.loadTracks(withMediaType: .video).first
            audio = try await asset.loadTracks(withMediaType: .audio).first
        } catch {
            throw MediaError.unsupported(path: path, reason: error.localizedDescription)
        }
        guard video != nil || audio != nil else { throw MediaError.unsupported(path: path, reason: "no video or audio tracks") }
        guard duration.isNumeric, duration.seconds > 0 else { throw MediaError.unsupported(path: path, reason: "it has no duration") }
        var size = PixelSize.zero
        var fps = 0.0
        if let video {
            let (natural, transform, nominal, minFrame) = try await video.load(.naturalSize, .preferredTransform, .nominalFrameRate, .minFrameDuration)
            let display = CGRect(origin: .zero, size: natural).applying(transform)
            size = PixelSize(width: Int(abs(display.width).rounded()), height: Int(abs(display.height).rounded()))
            // Variable-frame-rate files report an average; fall back to the shortest frame.
            fps = nominal > 0 ? Double(nominal) : (minFrame.isNumeric && minFrame.seconds > 0 ? 1 / minFrame.seconds : 30)
        }
        return MediaRef(path: path, kind: video == nil ? .audio : .video, duration: duration.seconds, size: size, fps: fps,
                        hasVideo: video != nil, hasAudio: audio != nil)
    }

    /// The media opened for composition (cached until the file changes).
    func load(_ media: MediaRef) async throws -> LoadedMedia {
        let key = try ContentKey.of(media.url)
        if let cached = loaded[media.id + "|" + key] { return cached }
        let directory = folder(key)
        let result: LoadedMedia = try await shared("load|\(media.id)|\(key)") {
            let url = media.kind == .image ? try await StillImage.movie(for: media.url, in: directory) : media.url
            return try await Self.open(url, media: media)
        }
        loaded[media.id + "|" + key] = result
        return result
    }

    private static func open(_ url: URL, media: MediaRef) async throws -> LoadedMedia {
        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        do {
            let video = media.hasVideo ? try await asset.loadTracks(withMediaType: .video).first : nil
            let audio = media.hasAudio ? try await asset.loadTracks(withMediaType: .audio).first : nil
            var natural = CGSize.zero, transform = CGAffineTransform.identity, videoRange = CMTimeRange.zero
            if let video { (natural, transform, videoRange) = try await video.load(.naturalSize, .preferredTransform, .timeRange) }
            let audioRange = try await audio?.load(.timeRange) ?? .zero
            return LoadedMedia(mediaID: media.id, asset: asset, videoTrack: video, audioTrack: audio, naturalSize: natural,
                               preferredTransform: transform, videoTimeRange: videoRange, audioTimeRange: audioRange,
                               isStill: media.kind == .image)
        } catch {
            throw MediaError.unsupported(path: media.path, reason: error.localizedDescription)
        }
    }

    // MARK: Thumbnails

    /// The heights thumbnails are stored at; a request gets the next one up.
    static let thumbnailHeights = [96, 192, 384]

    /// Seconds between stored thumbnails: half a second, or wider for long
    /// media so no file has more than about a thousand.
    static func thumbnailInterval(for media: MediaRef) -> Double { max(0.5, media.duration / 1000) }

    /// The frame nearest `seconds`, at least `height` pixels tall (up to 384).
    func thumbnail(_ media: MediaRef, at seconds: Double, height: Int) async throws -> CGImage {
        guard media.hasVideo else { throw MediaError.noVideo(path: media.path) }
        let bucket = Self.thumbnailHeights.first { $0 >= height } ?? Self.thumbnailHeights.last!
        let key = try ContentKey.of(media.url)
        let index = media.isUnbounded ? 0 : Int((max(0, seconds) / Self.thumbnailInterval(for: media)).rounded())
        let name = "\(key)/thumbs-\(bucket)/\(index)" as NSString
        if let image = thumbnails.object(forKey: name) { return image }
        let file = folder(key).appendingPathComponent("thumbs-\(bucket)/\(index).jpg")
        let image: CGImage = try await shared("thumb|\(name)") {
            try await Thumbnails.image(media, index: index, height: bucket, file: file)
        }
        thumbnails.setObject(image, forKey: name)
        return image
    }

    // MARK: Audio

    /// Audio levels across `range` (source seconds), one min/max pair per
    /// bucket, from the peaks pyramid (made on first use).
    func peaks(_ media: MediaRef, range: Range<Double>, buckets: Int, sampleRate: Int = 48_000) async throws -> [Peak] {
        guard media.hasAudio else { throw MediaError.noAudio(path: media.path) }
        let pyramid = try await audioCaches(media, sampleRate: sampleRate, progress: nil).peaks
        return pyramid.peaks(from: range.lowerBound, to: range.upperBound, buckets: buckets, sampleRate: sampleRate)
    }

    /// The decoded audio, memory-mapped, for scrubbing (made on first use).
    func scrubAudio(_ media: MediaRef, sampleRate: Int = 48_000) async throws -> ScrubAudio {
        guard media.hasAudio else { throw MediaError.noAudio(path: media.path) }
        return try await audioCaches(media, sampleRate: sampleRate, progress: nil).audio
    }

    private func audioCaches(_ media: MediaRef, sampleRate: Int, progress: (@Sendable (Double) -> Void)?) async throws -> (audio: ScrubAudio, peaks: PeakPyramid) {
        let key = try ContentKey.of(media.url)
        let directory = folder(key)
        if let cached = AudioCache.read(in: directory, sampleRate: sampleRate) { return cached }
        let result: AudioCacheResult = try await shared("audio|\(key)|\(sampleRate)") {
            try await AudioCache.generate(media, in: directory, sampleRate: sampleRate, progress: progress)
            guard let made = AudioCache.read(in: directory, sampleRate: sampleRate) else {
                throw MediaError.unsupported(path: media.path, reason: "its audio cache could not be read back")
            }
            return AudioCacheResult(audio: made.audio, peaks: made.peaks)
        }
        return (result.audio, result.peaks)
    }

    private struct AudioCacheResult: Sendable { let audio: ScrubAudio; let peaks: PeakPyramid }

    // MARK: Background preparation

    /// Generates every cache a media item will need (thumbnails at the
    /// filmstrip height, then the audio caches), reporting progress 0–1.
    /// Cancelling the task that iterates the stream stops the work.
    nonisolated func prepare(_ media: MediaRef, sampleRate: Int = 48_000) -> AsyncThrowingStream<Double, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let hasVideo = media.hasVideo, hasAudio = media.hasAudio
                    let videoShare = hasVideo ? (hasAudio ? 0.5 : 1.0) : 0
                    if hasVideo {
                        let count = media.isUnbounded ? 1 : max(1, Int((media.duration / Self.thumbnailInterval(for: media)).rounded(.up)))
                        for index in 0..<count {
                            try Task.checkCancellation()
                            _ = try await self.thumbnail(media, at: Double(index) * Self.thumbnailInterval(for: media), height: Self.thumbnailHeights[0])
                            continuation.yield(videoShare * Double(index + 1) / Double(count))
                        }
                    }
                    if hasAudio {
                        _ = try await self.audioCaches(media, sampleRate: sampleRate) { fraction in
                            continuation.yield(videoShare + (1 - videoShare) * fraction)
                        }
                    }
                    continuation.yield(1)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: Plumbing

    private func folder(_ key: String) -> URL { cacheDirectory.appendingPathComponent(key, isDirectory: true) }

    /// Runs `work` once per key however many tasks ask, off this actor.
    /// The work is cancelled once every task waiting on it is.
    private func shared<T: Sendable>(_ key: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        let waiter = UUID()
        if flights[key] == nil {
            let task = Task<any Sendable, Error>.detached(priority: .utility) { try await work() }
            flights[key] = Flight(id: UUID(), task: task, waiters: [])
        }
        flights[key]!.waiters.insert(waiter)
        let flight = flights[key]!
        let result = await withTaskCancellationHandler {
            await flight.task.result
        } onCancel: {
            Task { await self.abandon(key, flight: flight.id, waiter: waiter) }
        }
        if flights[key]?.id == flight.id { flights[key] = nil }
        return try result.get() as! T
    }

    private func abandon(_ key: String, flight: UUID, waiter: UUID) {
        guard flights[key]?.id == flight else { return }
        flights[key]!.waiters.remove(waiter)
        if flights[key]!.waiters.isEmpty {
            flights[key]!.task.cancel()
            flights[key] = nil
        }
    }
}

/// Names a file's caches by what the file is, not where it is.
enum ContentKey {
    /// A hex digest of device, inode, size and modification time.
    static func of(_ url: URL) throws -> String {
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw MediaError.offline(path: url.path) }
        let modified = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        let identity = "\(info.st_dev):\(info.st_ino):\(info.st_size):\(modified)"
        return SHA256.hash(data: Data(identity.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}
