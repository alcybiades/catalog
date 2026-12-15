import AVFoundation
import Foundation

/// A whole audio file's waveform at a fixed resolution: `peaks.count`
/// min/max buckets (the video editor's `Peak`, -1...1) spread evenly over
/// its duration. A bucket not read yet is `WaveformReducer.unread`
/// (min above max), so a waveform still loading draws what it has.
struct AudioWaveform: Equatable, Sendable {
    var peaks: [Peak]
    var duration: Double
    var isComplete: Bool

    /// The share of buckets read so far, 0–1.
    var loadedFraction: Double {
        guard !peaks.isEmpty else { return 0 }
        return Double(peaks.lazy.filter { !WaveformReducer.isUnread($0) }.count) / Double(peaks.count)
    }
}

/// The waveform's arithmetic, free of I/O so it can be tested: which bucket
/// a sample frame lands in, folding interleaved samples into buckets, and
/// folding buckets into as many columns as the view has pixels.
enum WaveformReducer {
    /// A bucket nothing has been folded into yet.
    static let unread = Peak(min: 1, max: -1)
    static func isUnread(_ peak: Peak) -> Bool { peak.min > peak.max }

    static func merge(_ a: Peak, _ b: Peak) -> Peak { Peak(min: Swift.min(a.min, b.min), max: Swift.max(a.max, b.max)) }

    /// The bucket that sample frame `frame` of `totalFrames` falls in. Frames
    /// past the end (a duration rounded short) go in the last bucket.
    static func bucket(frame: Int64, totalFrames: Int64, buckets: Int) -> Int {
        guard totalFrames > 0, buckets > 0 else { return 0 }
        let clamped = Swift.max(0, frame)
        guard clamped < totalFrames else { return buckets - 1 }
        return Int(clamped * Int64(buckets) / totalFrames)
    }

    /// The first frame of bucket `index` (the inverse of `bucket`).
    static func firstFrame(ofBucket index: Int, totalFrames: Int64, buckets: Int) -> Int64 {
        guard buckets > 0 else { return 0 }
        return (Int64(index) * totalFrames + Int64(buckets) - 1) / Int64(buckets)
    }

    /// Folds interleaved samples (`channels` per frame), the first at
    /// `firstFrame`, into `peaks`. Returns the buckets it touched.
    @discardableResult
    static func accumulate(_ samples: UnsafeBufferPointer<Float>, channels: Int, firstFrame: Int64, totalFrames: Int64,
                           into peaks: inout [Peak]) -> ClosedRange<Int>? {
        let channels = Swift.max(1, channels), buckets = peaks.count
        let frames = samples.count / channels
        guard frames > 0, buckets > 0, totalFrames > 0 else { return nil }
        let end = firstFrame + Int64(frames)
        var frame = Swift.max(0, firstFrame)
        var touched: ClosedRange<Int>?
        while frame < end {
            let index = bucket(frame: frame, totalFrames: totalFrames, buckets: buckets)
            let boundary = index == buckets - 1 ? end : Swift.min(end, Self.firstFrame(ofBucket: index + 1, totalFrames: totalFrames, buckets: buckets))
            var low = peaks[index].min, high = peaks[index].max
            let from = Int(frame - firstFrame) * channels, to = Int(boundary - firstFrame) * channels
            for sample in samples[from..<to] {
                low = Swift.min(low, sample)
                high = Swift.max(high, sample)
            }
            peaks[index] = Peak(min: low, max: high)
            touched = touched.map { $0.lowerBound...index } ?? index...index
            frame = Swift.max(boundary, frame + 1)
        }
        return touched
    }

    /// `count` columns over the buckets: each the lowest min and highest max
    /// of the buckets under it (unread ones skipped; a column with only unread
    /// buckets is unread). With more columns than buckets, each column takes
    /// the bucket under its middle.
    static func columns(_ peaks: [Peak], count: Int) -> [Peak] {
        guard count > 0, !peaks.isEmpty else { return [] }
        let n = peaks.count
        if count >= n {
            return (0..<count).map { peaks[Swift.min(n - 1, (2 * $0 + 1) * n / (2 * count))] }
        }
        return (0..<count).map { column in
            let lower = column * n / count, upper = Swift.max(lower + 1, (column + 1) * n / count)
            var result = unread
            for index in lower..<upper where !isUnread(peaks[index]) { result = merge(result, peaks[index]) }
            return result
        }
    }

    /// How much to enlarge the drawing so the loudest moment nearly fills
    /// the height: quiet takes stay readable, but silence isn't blown up
    /// into noise (at most 8×, +18 dB).
    static func gain(_ peaks: [Peak]) -> Float {
        var loudest: Float = 0
        for peak in peaks where !isUnread(peak) { loudest = Swift.max(loudest, abs(peak.min), abs(peak.max)) }
        guard loudest > 0 else { return 1 }
        return Swift.min(8, Swift.max(1, 0.95 / loudest))
    }
}

/// Reads an audio file's waveform off the main thread. Long files are split
/// into time ranges decoded in parallel, and what has been read so far is
/// handed to the main thread a few times a second, so a two-hour recording
/// fills in progressively instead of after a wait. Finished waveforms are
/// kept in memory and on disk (keyed by the file's identity, size and date,
/// like the video editor's caches), so reopening one is instant.
final class WaveformLoader: @unchecked Sendable {
    /// Buckets per file: enough for a 4K-wide view at 2×, small enough
    /// (64 KB) to cache freely.
    static let bucketCount = 8192

    /// Caches/com.grant.catalog/Waveforms-v1, or a per-run folder in tests.
    static var cacheDirectory: URL = {
        if AppState.isTesting { return AppState.supportDirectory.appendingPathComponent("Caches/Waveforms", isDirectory: true) }
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.grant.catalog/Waveforms-v1", isDirectory: true)
    }()

    private static let memory: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 48
        return cache
    }()
    private final class Box { let waveform: AudioWaveform; init(_ waveform: AudioWaveform) { self.waveform = waveform } }

    /// The sample rate decoded at: plenty for an overview, and lower for long
    /// files, where each bucket spans far more samples than the rate matters.
    static func decodeRate(duration: Double) -> Double {
        duration > 1200 ? 8000 : duration > 120 ? 22050 : 44100
    }

    /// How many ranges to decode at once.
    static func segmentCount(duration: Double) -> Int {
        guard duration > 90 else { return 1 }
        return Swift.max(1, Swift.min(8, ProcessInfo.processInfo.activeProcessorCount - 1, Int(duration / 45)))
    }

    // MARK: Cache

    static func cacheKey(_ url: URL) -> String? { try? ContentKey.of(url) }

    /// A finished waveform for this version of the file, if one was made.
    static func cached(_ url: URL) -> AudioWaveform? {
        guard let key = cacheKey(url) else { return nil }
        if let hit = memory.object(forKey: key as NSString) { return hit.waveform }
        guard let data = try? Data(contentsOf: cacheDirectory.appendingPathComponent("\(key).wave")),
              let waveform = decode(data) else { return nil }
        memory.setObject(Box(waveform), forKey: key as NSString)
        return waveform
    }

    private static func store(_ waveform: AudioWaveform, key: String) {
        memory.setObject(Box(waveform), forKey: key as NSString)
        try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? encode(waveform).write(to: cacheDirectory.appendingPathComponent("\(key).wave"), options: .atomic)
    }

    private static let magic: UInt32 = 0x4341_5731 // "CAW1"

    static func encode(_ waveform: AudioWaveform) -> Data {
        var data = Data(capacity: 16 + waveform.peaks.count * 8)
        withUnsafeBytes(of: magic.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(waveform.peaks.count).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: waveform.duration.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        for peak in waveform.peaks {
            withUnsafeBytes(of: peak.min.bitPattern.littleEndian) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: peak.max.bitPattern.littleEndian) { data.append(contentsOf: $0) }
        }
        return data
    }

    static func decode(_ data: Data) -> AudioWaveform? {
        guard data.count >= 16 else { return nil }
        return data.withUnsafeBytes { raw -> AudioWaveform? in
            guard UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self)) == magic else { return nil }
            let count = Int(UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
            let duration = Double(bitPattern: UInt64(littleEndian: raw.loadUnaligned(fromByteOffset: 8, as: UInt64.self)))
            guard count > 0, data.count == 16 + count * 8 else { return nil }
            let peaks = (0..<count).map { index in
                Peak(min: Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 16 + index * 8, as: UInt32.self))),
                     max: Float(bitPattern: UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: 20 + index * 8, as: UInt32.self))))
            }
            return AudioWaveform(peaks: peaks, duration: duration, isComplete: true)
        }
    }

    // MARK: Loading

    private let url: URL
    private let lock = NSLock()
    private var peaks: [Peak]
    private var revision = 0
    private var cancelled = false
    private var duration = 0.0
    private var timer: Timer?

    private init(url: URL) {
        self.url = url
        peaks = Array(repeating: WaveformReducer.unread, count: Self.bucketCount)
    }

    /// Reads `url`'s waveform. `progress` gets what has been read so far,
    /// on the main thread, a few times a second; `completion` gets the whole
    /// waveform (or nil if the file has no readable sound) and comes last.
    /// A cached waveform completes at once. Keep the loader to `cancel` it.
    @discardableResult
    static func load(_ url: URL, progress: @escaping (AudioWaveform) -> Void,
                     completion: @escaping (AudioWaveform?) -> Void) -> WaveformLoader? {
        precondition(Thread.isMainThread)
        if let cached = cached(url) { completion(cached); return nil }
        let loader = WaveformLoader(url: url)
        loader.start(progress: progress, completion: completion)
        return loader
    }

    func cancel() {
        lock.lock(); cancelled = true; lock.unlock()
        timer?.invalidate()
        timer = nil
    }

    private var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }

    private func snapshot(complete: Bool) -> AudioWaveform {
        lock.lock(); defer { lock.unlock() }
        return AudioWaveform(peaks: peaks, duration: duration, isComplete: complete)
    }

    private func start(progress: @escaping (AudioWaveform) -> Void, completion: @escaping (AudioWaveform?) -> Void) {
        var shown = -1
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.lock.lock(); let revision = self.revision; self.lock.unlock()
            guard revision != shown, revision > 0 else { return }
            shown = revision
            progress(self.snapshot(complete: false))
        }
        let key = Self.cacheKey(url)
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            let ok = read()
            var result: AudioWaveform?
            if ok, !isCancelled {
                lock.lock()
                // Buckets past the sound's end (a container longer than its track) are silence.
                peaks = peaks.map { WaveformReducer.isUnread($0) ? Peak(min: 0, max: 0) : $0 }
                lock.unlock()
                let finished = snapshot(complete: true)
                if let key { Self.store(finished, key: key) }
                result = finished
            }
            DispatchQueue.main.async { [self] in
                guard !isCancelled else { return }
                timer?.invalidate()
                timer = nil
                completion(result)
            }
        }
    }

    /// Decodes the file, in parallel ranges when it's long. Blocks.
    private func read() -> Bool {
        let asset = AVURLAsset(url: url)
        guard let found = MediaThumbnail.blocking({ try await asset.loadTracks(withMediaType: .audio).first }), let track = found,
              let length = MediaThumbnail.blocking({ try await asset.load(.duration) }), length.isNumeric, length.seconds > 0 else { return false }
        let seconds = length.seconds
        lock.lock(); duration = seconds; lock.unlock()
        let rate = Self.decodeRate(duration: seconds)
        let totalFrames = Int64((seconds * rate).rounded(.up))
        let segments = Self.segmentCount(duration: seconds)
        var failures = 0
        let failureLock = NSLock()
        DispatchQueue.concurrentPerform(iterations: segments) { index in
            let start = seconds * Double(index) / Double(segments), end = seconds * Double(index + 1) / Double(segments)
            let range = segments == 1 ? nil : CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 48_000),
                                                         end: CMTime(seconds: end, preferredTimescale: 48_000))
            if !readSegment(asset: asset, track: track, range: range, rate: rate, totalFrames: totalFrames) {
                failureLock.lock(); failures += 1; failureLock.unlock()
            }
        }
        return failures == 0
    }

    private func readSegment(asset: AVAsset, track: AVAssetTrack, range: CMTimeRange?, rate: Double, totalFrames: Int64) -> Bool {
        guard let reader = try? AVAssetReader(asset: asset) else { return false }
        if let range { reader.timeRange = range }
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { return false }
        reader.add(output)
        guard reader.startReading() else { return false }
        var local = Array(repeating: WaveformReducer.unread, count: Self.bucketCount)
        var pending: ClosedRange<Int>?
        var lastFlush = Date()
        var samples: [Float] = []
        func flush() {
            guard let touched = pending else { return }
            lock.lock()
            for index in touched where !WaveformReducer.isUnread(local[index]) {
                peaks[index] = WaveformReducer.merge(peaks[index], local[index])
            }
            revision += 1
            lock.unlock()
            pending = nil
        }
        while let buffer = output.copyNextSampleBuffer() {
            if isCancelled { reader.cancelReading(); return false }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            let length = CMBlockBufferGetDataLength(block)
            guard length >= 8 else { continue }
            let count = length / 4
            if samples.count < count { samples = [Float](repeating: 0, count: count) }
            let status = samples.withUnsafeMutableBytes {
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: $0.baseAddress!)
            }
            guard status == kCMBlockBufferNoErr else { continue }
            let pts = CMSampleBufferGetPresentationTimeStamp(buffer)
            let first = pts.isNumeric ? Int64((pts.seconds * rate).rounded()) : 0
            let touched = samples.withUnsafeBufferPointer {
                WaveformReducer.accumulate(UnsafeBufferPointer(rebasing: $0[0..<count]), channels: 2, firstFrame: first,
                                           totalFrames: totalFrames, into: &local)
            }
            if let touched {
                pending = pending.map { Swift.min($0.lowerBound, touched.lowerBound)...Swift.max($0.upperBound, touched.upperBound) } ?? touched
            }
            if Date().timeIntervalSince(lastFlush) > 0.1 { flush(); lastFlush = Date() }
        }
        flush()
        return reader.status == .completed
    }
}
