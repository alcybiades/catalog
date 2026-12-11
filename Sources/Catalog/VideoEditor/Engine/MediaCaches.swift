import AVFoundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

/// One waveform column: the lowest and highest sample in it, -1...1.
struct Peak: Equatable, Sendable {
    var min: Float
    var max: Float
}

/// A media file's decoded audio: interleaved stereo 16-bit PCM at the
/// project's sample rate, memory-mapped so any moment is a pointer away.
struct ScrubAudio: Sendable {
    static let channels = 2
    /// The mapped file. Index `frame * 2 + channel`.
    let data: Data
    let sampleRate: Int
    var frameCount: Int { data.count / (2 * Self.channels) }
    var duration: Double { Double(frameCount) / Double(sampleRate) }

    func withSamples<R>(_ body: (UnsafeBufferPointer<Int16>) throws -> R) rethrows -> R {
        try data.withUnsafeBytes { try body($0.bindMemory(to: Int16.self)) }
    }

    /// The sample frame at a source time.
    func frame(atSeconds seconds: Double) -> Int { Int((seconds * Double(sampleRate)).rounded(.down)) }
}

/// Min/max pairs over buckets of `bucketFrames` samples (level 0), then
/// pairs of those, and so on up to one bucket: any zoom reads at most a
/// few entries per pixel. Finer than level 0 it reads the PCM itself.
struct PeakPyramid: Sendable {
    static let magic: UInt32 = 0x434B_5031 // "CKP1"
    static let headerSize = 16
    let data: Data
    let bucketFrames: Int
    let frameCount: Int
    let audio: ScrubAudio
    /// Entry offsets (in min/max pairs) and counts per level.
    private let levels: [(offset: Int, count: Int)]

    init?(data: Data, audio: ScrubAudio) {
        guard data.count >= Self.headerSize else { return nil }
        let (magic, bucket, frames) = data.withUnsafeBytes {
            ($0.loadUnaligned(fromByteOffset: 0, as: UInt32.self), $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self),
             $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self))
        }
        guard magic == Self.magic, bucket > 0 else { return nil }
        self.data = data
        self.audio = audio
        bucketFrames = Int(bucket)
        frameCount = Int(frames)
        levels = Self.layout(frames: frameCount, bucket: bucketFrames)
        guard Self.headerSize + 4 * (levels.last.map { $0.offset + $0.count } ?? 0) <= data.count else { return nil }
    }

    static func layout(frames: Int, bucket: Int) -> [(offset: Int, count: Int)] {
        var result: [(Int, Int)] = []
        var count = max(1, (frames + bucket - 1) / bucket), offset = 0
        while true {
            result.append((offset, count))
            if count == 1 { break }
            offset += count
            count = (count + 1) / 2
        }
        return result
    }

    /// `buckets` peaks spanning source seconds `start..<end`.
    func peaks(from start: Double, to end: Double, buckets: Int, sampleRate: Int) -> [Peak] {
        guard buckets > 0, end > start else { return [] }
        let first = start * Double(sampleRate), span = (end - start) * Double(sampleRate) / Double(buckets)
        var level = 0
        while level + 1 < levels.count, Double(bucketFrames << (level + 1)) <= span { level += 1 }
        let fine = Double(bucketFrames) > span
        return (0..<buckets).map { index in
            let lower = Int(first + Double(index) * span), upper = max(lower + 1, Int(first + Double(index + 1) * span))
            return fine ? pcmPeak(lower..<upper) : levelPeak(level, frames: lower..<upper)
        }
    }

    private func levelPeak(_ level: Int, frames: Range<Int>) -> Peak {
        let size = bucketFrames << level, (offset, count) = levels[level]
        let lower = max(0, frames.lowerBound / size), upper = min(count, (frames.upperBound + size - 1) / size)
        guard lower < upper else { return Peak(min: 0, max: 0) }
        return data.withUnsafeBytes { raw in
            let pairs = UnsafeRawBufferPointer(rebasing: raw[Self.headerSize...]).bindMemory(to: Int16.self)
            var low = Int16.max, high = Int16.min
            for entry in (offset + lower)..<(offset + upper) {
                low = Swift.min(low, pairs[entry * 2]); high = Swift.max(high, pairs[entry * 2 + 1])
            }
            return Peak(min: Float(low) / 32768, max: Float(high) / 32768)
        }
    }

    private func pcmPeak(_ frames: Range<Int>) -> Peak {
        audio.withSamples { samples in
            let lower = max(0, frames.lowerBound) * 2, upper = min(audio.frameCount, frames.upperBound) * 2
            guard lower < upper else { return Peak(min: 0, max: 0) }
            var low = Int16.max, high = Int16.min
            for index in lower..<upper { low = Swift.min(low, samples[index]); high = Swift.max(high, samples[index]) }
            return Peak(min: Float(low) / 32768, max: Float(high) / 32768)
        }
    }
}

/// The scrub-audio PCM and the peaks made from it in the same pass.
enum AudioCache {
    static let bucketFrames = 256

    static func pcmFile(in directory: URL, sampleRate: Int) -> URL { directory.appendingPathComponent("audio-\(sampleRate).pcm") }
    static func peaksFile(in directory: URL, sampleRate: Int) -> URL { directory.appendingPathComponent("peaks-\(sampleRate).bin") }

    /// Both caches, if a previous run (or launch) finished making them.
    static func read(in directory: URL, sampleRate: Int) -> (audio: ScrubAudio, peaks: PeakPyramid)? {
        guard let pcm = try? Data(contentsOf: pcmFile(in: directory, sampleRate: sampleRate), options: .alwaysMapped),
              let peaks = try? Data(contentsOf: peaksFile(in: directory, sampleRate: sampleRate), options: .alwaysMapped) else { return nil }
        let audio = ScrubAudio(data: pcm, sampleRate: sampleRate)
        guard let pyramid = PeakPyramid(data: peaks, audio: audio) else { return nil }
        return (audio, pyramid)
    }

    /// Decodes the media's audio once, writing the PCM and its peaks. Files
    /// appear atomically and only when complete; cancellation leaves none.
    static func generate(_ media: MediaRef, in directory: URL, sampleRate: Int, progress: (@Sendable (Double) -> Void)?) async throws {
        let asset = AVURLAsset(url: media.url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw MediaError.noAudio(path: media.path) }
        let duration = try await asset.load(.duration).seconds
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent("audio-\(sampleRate).\(UUID().uuidString).partial")
        FileManager.default.createFile(atPath: temporary.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let handle = try FileHandle(forWritingTo: temporary)
        defer { try? handle.close() }

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        reader.add(output)
        guard reader.startReading() else {
            throw MediaError.unsupported(path: media.path, reason: reader.error?.localizedDescription ?? "its audio can't be decoded")
        }
        var peaks = PeakAccumulator(bucketFrames: bucketFrames)
        var written = 0
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            // Audio that starts late (encoder priming, an offset track) is padded so frame n is at n / rate seconds.
            let start = Int((CMSampleBufferGetPresentationTimeStamp(buffer).seconds * Double(sampleRate)).rounded())
            if start > written {
                let silence = Data(count: (start - written) * 4)
                try handle.write(contentsOf: silence)
                silence.withUnsafeBytes { peaks.add($0.bindMemory(to: Int16.self)) }
                written = start
            }
            var chunk = Data(count: CMBlockBufferGetDataLength(block))
            let status = chunk.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: $0.count, destination: $0.baseAddress!) }
            guard status == noErr else { continue }
            try handle.write(contentsOf: chunk)
            chunk.withUnsafeBytes { peaks.add($0.bindMemory(to: Int16.self)) }
            written += chunk.count / 4
            if duration > 0 { progress?(min(1, Double(written) / (duration * Double(sampleRate)))) }
        }
        guard reader.status == .completed else {
            throw MediaError.unsupported(path: media.path, reason: reader.error?.localizedDescription ?? "its audio stopped decoding")
        }
        try handle.close()
        try peaks.encoded(frames: written).write(to: peaksFile(in: directory, sampleRate: sampleRate), options: .atomic)
        let destination = pcmFile(in: directory, sampleRate: sampleRate)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
    }
}

/// Builds level 0 of a peak pyramid while the audio streams past.
private struct PeakAccumulator {
    let bucketFrames: Int
    private var pairs: [Int16] = []
    private var low = Int16.max, high = Int16.min, framesInBucket = 0

    init(bucketFrames: Int) { self.bucketFrames = bucketFrames }

    mutating func add(_ samples: UnsafeBufferPointer<Int16>) {
        var index = 0
        while index + 1 < samples.count {
            low = min(low, samples[index], samples[index + 1])
            high = max(high, samples[index], samples[index + 1])
            framesInBucket += 1
            if framesInBucket == bucketFrames { flush() }
            index += 2
        }
    }

    private mutating func flush() {
        pairs.append(low); pairs.append(high)
        low = .max; high = .min; framesInBucket = 0
    }

    /// The header and every level, each pair of buckets merged into the next.
    mutating func encoded(frames: Int) -> Data {
        if framesInBucket > 0 || pairs.isEmpty {
            if framesInBucket == 0 { low = 0; high = 0 }
            flush()
        }
        var all = pairs, level = pairs
        while level.count > 2 {
            var next: [Int16] = []
            next.reserveCapacity(level.count / 2 + 2)
            var index = 0
            while index < level.count {
                let pairEnd = min(index + 4, level.count)
                var l = Int16.max, h = Int16.min
                for entry in stride(from: index, to: pairEnd, by: 2) { l = min(l, level[entry]); h = max(h, level[entry + 1]) }
                next.append(l); next.append(h)
                index += 4
            }
            all += next
            level = next
        }
        var data = Data(capacity: PeakPyramid.headerSize + all.count * 2)
        withUnsafeBytes(of: PeakPyramid.magic.littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt32(bucketFrames).littleEndian) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: UInt64(frames).littleEndian) { data.append(contentsOf: $0) }
        all.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}

/// Thumbnail files: `thumbs-<height>/<index>.jpg` in a media's cache folder.
enum Thumbnails {
    static func image(_ media: MediaRef, index: Int, height: Int, file: URL) async throws -> CGImage {
        if let source = CGImageSourceCreateWithURL(file as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
            return image
        }
        let image: CGImage
        if media.kind == .image {
            guard let still = StillImage.image(at: media.url, maxPixels: height * 4, fittingHeight: height) else {
                throw MediaError.unsupported(path: media.path, reason: "not a readable image")
            }
            image = still
        } else {
            let asset = AVURLAsset(url: media.url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            let aspect = media.size.height > 0 ? Double(media.size.width) / Double(media.size.height) : 16.0 / 9
            generator.maximumSize = CGSize(width: (Double(height) * aspect).rounded(.up), height: Double(height))
            let interval = MediaLibrary.thumbnailInterval(for: media)
            let tolerance = CMTime(seconds: interval / 2, preferredTimescale: 600)
            generator.requestedTimeToleranceBefore = tolerance
            generator.requestedTimeToleranceAfter = tolerance
            let seconds = min(Double(index) * interval, max(0, media.duration - 0.05))
            do {
                image = try await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            } catch {
                throw MediaError.unsupported(path: media.path, reason: error.localizedDescription)
            }
        }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = NSMutableData()
        if let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) {
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary)
            if CGImageDestinationFinalize(destination) { try? (data as Data).write(to: file, options: .atomic) }
        }
        return image
    }
}

/// Still images: their size, pixels, and the tiny movie that lets a
/// composition hold one on screen for any duration.
enum StillImage {
    /// Display size, after the file's EXIF orientation.
    static func size(of url: URL) -> PixelSize? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return (5...8).contains(orientation) ? PixelSize(width: height, height: width) : PixelSize(width: width, height: height)
    }

    /// The image upright, no larger than `maxPixels` on its long side, and
    /// scaled to `fittingHeight` when given.
    static func image(at url: URL, maxPixels: Int, fittingHeight: Int? = nil) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), let size = size(of: url) else { return nil }
        var longest = maxPixels
        if let fittingHeight, size.height > 0 {
            longest = min(maxPixels, Int((Double(fittingHeight) * Double(max(size.width, size.height)) / Double(size.height)).rounded()))
        }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, longest), kCGImageSourceShouldCacheImmediately: true,
        ] as CFDictionary)
    }

    /// How long the generated movie's single frame lasts; clips stretch it.
    static let movieDuration = CMTime(value: 1, timescale: 1)

    /// The still as a one-frame ProRes 4444 movie (keeping any transparency),
    /// made once per file version and kept in its cache folder.
    static func movie(for url: URL, in directory: URL) async throws -> URL {
        let destination = directory.appendingPathComponent("still.mov")
        if FileManager.default.fileExists(atPath: destination.path) { return destination }
        guard let image = image(at: url, maxPixels: 4096) else { throw MediaError.unsupported(path: url.path, reason: "not a readable image") }
        // Encoders want even dimensions.
        let width = max(2, image.width / 2 * 2), height = max(2, image.height / 2 * 2)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temporary = directory.appendingPathComponent("still.\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let writer = try AVAssetWriter(outputURL: temporary, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.proRes4444, AVVideoWidthKey: width, AVVideoHeightKey: height,
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? MediaError.unsupported(path: url.path, reason: "can't encode it") }
        writer.startSession(atSourceTime: .zero)
        guard let pool = adaptor.pixelBufferPool else { throw MediaError.unsupported(path: url.path, reason: "no pixel buffers") }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw MediaError.unsupported(path: url.path, reason: "no pixel buffer") }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height, bitsPerComponent: 8,
                                   bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                   bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue) {
            context.clear(CGRect(x: 0, y: 0, width: width, height: height))
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
        guard adaptor.append(buffer, withPresentationTime: .zero) else {
            throw writer.error ?? MediaError.unsupported(path: url.path, reason: "can't encode it")
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: movieDuration)
        await writer.finishWriting()
        guard writer.status == .completed else { throw writer.error ?? MediaError.unsupported(path: url.path, reason: "can't encode it") }
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temporary, to: destination)
        return destination
    }
}
