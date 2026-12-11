import AVFoundation
import CoreText
import Accelerate
import ImageIO
import UniformTypeIdentifiers

/// An 8-bit colour, for fixture backgrounds and for reading pixels back.
struct RGB: Equatable, CustomStringConvertible {
    var r: Int, g: Int, b: Int
    var description: String { "rgb(\(r),\(g),\(b))" }
    var cgColor: CGColor { CGColor(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: 1) }
    /// Within `tolerance` per channel (video codecs and colour conversion wobble a little).
    func isClose(to other: RGB, tolerance: Int = 24) -> Bool {
        abs(r - other.r) <= tolerance && abs(g - other.g) <= tolerance && abs(b - other.b) <= tolerance
    }
    func scaled(_ factor: Double) -> RGB { RGB(r: Int(Double(r) * factor), g: Int(Double(g) * factor), b: Int(Double(b) * factor)) }
    static func mix(_ a: RGB, _ b: RGB, _ t: Double) -> RGB {
        RGB(r: Int(Double(a.r) * (1 - t) + Double(b.r) * t), g: Int(Double(a.g) * (1 - t) + Double(b.g) * t), b: Int(Double(a.b) * (1 - t) + Double(b.b) * t))
    }
    static let black = RGB(r: 0, g: 0, b: 0)
}

/// A generated movie, sound file or still, and what was burned into it.
struct Fixture {
    enum Sound { case tone(Double), clicks }
    let name: String
    let url: URL
    var color: RGB
    let fps: FrameRate
    let frames: Int
    /// Upright size, as displayed.
    let size: PixelSize
    let codec: AVVideoCodecType?
    let sound: Sound?
    let rotated: Bool
    var seconds: Double { fps.seconds(ofFrame: frames) }
}

/// Writes short fixture media with a burned-in frame number, so a test can
/// render a composition and read back exactly which source frame it shows.
///
/// Each video frame is a solid colour (distinct per fixture) with:
/// - a band across the top 1/6 of 16 blocks: block 0 white and block 15
///   black as markers, blocks 1–14 the frame number in binary (MSB first,
///   white = 1), large enough to survive compression and scaling;
/// - the frame number in large digits in the middle, for people;
/// - the bottom-left corner left plain, to sample the colour.
enum FixtureMedia {
    static let toneAmplitude = 0.5

    /// The standard set, generated into `directory`.
    static func generate(in directory: URL) async throws -> [String: Fixture] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var fixtures: [Fixture] = [
            Fixture(name: "red", url: directory.appendingPathComponent("red.mov"), color: RGB(r: 220, g: 40, b: 40), fps: .fps30, frames: 90,
                    size: PixelSize(width: 640, height: 360), codec: .h264, sound: .tone(440), rotated: false),
            Fixture(name: "green", url: directory.appendingPathComponent("green.mov"), color: RGB(r: 40, g: 200, b: 60), fps: .fps30, frames: 90,
                    size: PixelSize(width: 640, height: 360), codec: .h264, sound: .tone(660), rotated: false),
            Fixture(name: "blue", url: directory.appendingPathComponent("blue.mp4"), color: RGB(r: 40, g: 70, b: 220), fps: .fps25, frames: 75,
                    size: PixelSize(width: 480, height: 270), codec: .hevc, sound: .clicks, rotated: false),
            Fixture(name: "ntsc", url: directory.appendingPathComponent("ntsc.mov"), color: RGB(r: 230, g: 200, b: 40), fps: .fps29_97, frames: 60,
                    size: PixelSize(width: 640, height: 360), codec: .h264, sound: nil, rotated: false),
            Fixture(name: "prores", url: directory.appendingPathComponent("prores.mov"), color: RGB(r: 200, g: 60, b: 200), fps: .fps24, frames: 48,
                    size: PixelSize(width: 640, height: 360), codec: .proRes422, sound: .tone(330), rotated: false),
            Fixture(name: "portrait", url: directory.appendingPathComponent("portrait.mov"), color: RGB(r: 60, g: 200, b: 200), fps: .fps30, frames: 60,
                    size: PixelSize(width: 360, height: 640), codec: .h264, sound: nil, rotated: true),
        ]
        for fixture in fixtures { try await writeMovie(fixture) }
        let vfr = Fixture(name: "vfr", url: directory.appendingPathComponent("vfr.mov"), color: RGB(r: 120, g: 120, b: 220), fps: .fps30, frames: 60,
                          size: PixelSize(width: 320, height: 180), codec: .h264, sound: nil, rotated: false)
        try await writeMovie(vfr, variableTiming: true)
        fixtures.append(vfr)
        let tone = Fixture(name: "tone", url: directory.appendingPathComponent("tone.wav"), color: .black, fps: .fps30, frames: 90,
                           size: .zero, codec: nil, sound: .tone(1000), rotated: false)
        try writeSound(tone)
        fixtures.append(tone)
        let still = Fixture(name: "still", url: directory.appendingPathComponent("still.png"), color: RGB(r: 250, g: 140, b: 20), fps: .fps30, frames: 1,
                            size: PixelSize(width: 800, height: 600), codec: nil, sound: nil, rotated: false)
        try writeStill(still)
        fixtures.append(still)
        return Dictionary(uniqueKeysWithValues: fixtures.map { ($0.name, $0) })
    }

    // MARK: Pictures

    /// Draws frame `number` upright, `size` pixels, into a BGRA bitmap.
    static func drawFrame(_ number: Int, color: RGB, size: PixelSize, into context: CGContext) {
        let width = CGFloat(size.width), height = CGFloat(size.height)
        context.setFillColor(color.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        // CG's origin is bottom-left: the band is at the top of the picture.
        let band = height / 6, block = width / 16
        for index in 0..<16 {
            let bit: Bool
            switch index {
            case 0: bit = true
            case 15: bit = false
            default: bit = (number >> (14 - index)) & 1 == 1
            }
            context.setFillColor(bit ? CGColor(gray: 1, alpha: 1) : CGColor(gray: 0, alpha: 1))
            context.fill(CGRect(x: CGFloat(index) * block, y: height - band, width: block, height: band))
        }
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, height * 0.3, nil)
        let text = NSAttributedString(string: "\(number)", attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 1, alpha: 1),
        ])
        let line = CTLineCreateWithAttributedString(text)
        let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        context.textPosition = CGPoint(x: (width - bounds.width) / 2 - bounds.minX, y: (height - bounds.height) / 2 - bounds.minY)
        CTLineDraw(line, context)
    }

    /// Reads a burned-in frame number from a frame showing the fixture
    /// within `rect` (in the image's top-left-origin pixels; default whole).
    static func frameNumber(in image: CGImage, rect: CGRect? = nil) -> Int? {
        let rect = rect ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let pixels = Pixels(image)
        let y = rect.minY + rect.height / 12
        var number = 0
        for index in 0..<16 {
            let x = rect.minX + rect.width / 16 * (CGFloat(index) + 0.5)
            let luma = pixels.color(x: Int(x), y: Int(y)).luma
            let bit: Bool
            if luma > 170 { bit = true } else if luma < 85 { bit = false } else { return nil }
            switch index {
            case 0: if !bit { return nil }
            case 15: if bit { return nil }
            default: number = number << 1 | (bit ? 1 : 0)
            }
        }
        return number
    }

    /// The plain fixture colour in the bottom-left corner of `rect`.
    static func cornerColor(in image: CGImage, rect: CGRect? = nil) -> RGB {
        let rect = rect ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return Pixels(image).color(x: Int(rect.minX + rect.width * 0.1), y: Int(rect.maxY - rect.height * 0.1))
    }

    // MARK: Writers

    static func writeMovie(_ fixture: Fixture, variableTiming: Bool = false, keyFrameInterval: Int = 15, bitRate: Int = 8_000_000) async throws {
        try? FileManager.default.removeItem(at: fixture.url)
        let fileType: AVFileType = fixture.url.pathExtension == "mp4" ? .mp4 : .mov
        let writer = try AVAssetWriter(outputURL: fixture.url, fileType: fileType)
        // A rotated fixture is stored landscape and displayed portrait, as phones do.
        let stored = fixture.rotated ? PixelSize(width: fixture.size.height, height: fixture.size.width) : fixture.size
        var settings: [String: Any] = [AVVideoCodecKey: fixture.codec!, AVVideoWidthKey: stored.width, AVVideoHeightKey: stored.height]
        if fixture.codec != .proRes422 {
            settings[AVVideoCompressionPropertiesKey] = [AVVideoAverageBitRateKey: bitRate, AVVideoMaxKeyFrameIntervalKey: keyFrameInterval]
        }
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = false
        if fixture.rotated { video.transform = CGAffineTransform(a: 0, b: 1, c: -1, d: 0, tx: CGFloat(stored.height), ty: 0) }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: stored.width, kCVPixelBufferHeightKey as String: stored.height,
        ])
        writer.add(video)
        var audio: AVAssetWriterInput?
        if fixture.sound != nil {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 192_000,
            ])
            input.expectsMediaDataInRealTime = false
            writer.add(input)
            audio = input
        }
        guard writer.startWriting() else { throw writer.error! }
        writer.startSession(atSourceTime: .zero)

        var times: [CMTime] = [.zero]
        for frame in 0..<fixture.frames {
            let step = variableTiming ? CMTime(value: 1, timescale: frame % 2 == 0 ? 24 : 40) : fixture.fps.frameDuration
            times.append(CMTimeAdd(times[frame], step))
        }
        let end = times.removeLast()
        // The writer interleaves its inputs, so feed both as each is ready rather than one after the other.
        let totalSamples = fixture.sound == nil ? 0 : Int(end.seconds * 48_000)
        var frame = 0, sample = 0
        while frame < times.count || sample < totalSamples {
            var progressed = false
            if frame < times.count, video.isReadyForMoreMediaData {
                let buffer = try pixelBuffer(adaptor.pixelBufferPool!, frame: frame, fixture: fixture, stored: stored)
                guard adaptor.append(buffer, withPresentationTime: times[frame]) else { throw writer.error! }
                frame += 1
                if frame == times.count { video.markAsFinished() }
                progressed = true
            }
            if let audio, let sound = fixture.sound, sample < totalSamples, audio.isReadyForMoreMediaData {
                let count = min(4800, totalSamples - sample)
                guard audio.append(try audioBuffer(sound, from: sample, count: count)) else { throw writer.error! }
                sample += count
                if sample == totalSamples { audio.markAsFinished() }
                progressed = true
            }
            if !progressed { try await Task.sleep(for: .milliseconds(2)) }
        }
        writer.endSession(atSourceTime: end)
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }

    private static func pixelBuffer(_ pool: CVPixelBufferPool, frame: Int, fixture: Fixture, stored: PixelSize) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        let upright = bitmap(fixture.size)
        drawFrame(frame, color: fixture.color, size: fixture.size, into: upright)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        var destination = vImage_Buffer(data: CVPixelBufferGetBaseAddress(buffer), height: vImagePixelCount(stored.height),
                                         width: vImagePixelCount(stored.width), rowBytes: CVPixelBufferGetBytesPerRow(buffer))
        var source = vImage_Buffer(data: upright.data, height: vImagePixelCount(fixture.size.height),
                                   width: vImagePixelCount(fixture.size.width), rowBytes: upright.bytesPerRow)
        // Stored = upright turned a quarter anticlockwise; the track's transform turns it back.
        let rotation = UInt8(fixture.rotated ? kRotate90DegreesCounterClockwise : kRotate0DegreesClockwise)
        var black: [UInt8] = [0, 0, 0, 255]
        vImageRotate90_ARGB8888(&source, &destination, rotation, &black, vImage_Flags(kvImageNoFlags))
        return buffer
    }

    static func bitmap(_ size: PixelSize) -> CGContext {
        CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                  bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
    }

    /// Interleaved stereo 16-bit samples of a fixture's sound, from sample `start`.
    static func samples(_ sound: Fixture.Sound, from start: Int, count: Int) -> [Int16] {
        var samples = [Int16](repeating: 0, count: count * 2)
        for index in 0..<count {
            let t = Double(start + index) / 48_000
            let value: Double
            switch sound {
            case .tone(let frequency): value = toneAmplitude * sin(2 * .pi * frequency * t)
            case .clicks: value = (start + index) % 24_000 < 480 ? 0.8 : 0
            }
            let sample = Int16(value * 32767)
            samples[index * 2] = sample
            samples[index * 2 + 1] = sample
        }
        return samples
    }

    private static func audioBuffer(_ sound: Fixture.Sound, from start: Int, count: Int) throws -> CMSampleBuffer {
        var description = AudioStreamBasicDescription(mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
                                                      mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                                                      mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2,
                                                      mBitsPerChannel: 16, mReserved: 0)
        var format: CMAudioFormatDescription?
        CMAudioFormatDescriptionCreate(allocator: nil, asbd: &description, layoutSize: 0, layout: nil, magicCookieSize: 0,
                                       magicCookie: nil, extensions: nil, formatDescriptionOut: &format)
        let data = samples(sound, from: start, count: count)
        var block: CMBlockBuffer?
        CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: data.count * 2, blockAllocator: nil,
                                           customBlockSource: nil, offsetToData: 0, dataLength: data.count * 2, flags: 0, blockBufferOut: &block)
        _ = data.withUnsafeBytes { CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: block!, offsetIntoDestination: 0, dataLength: $0.count) }
        var buffer: CMSampleBuffer?
        CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: block!, formatDescription: format!, sampleCount: count,
                                                             presentationTimeStamp: CMTime(value: CMTimeValue(start), timescale: 48_000),
                                                             packetDescriptions: nil, sampleBufferOut: &buffer)
        guard let buffer else { throw CocoaError(.fileWriteUnknown) }
        return buffer
    }

    /// An uncompressed WAV, so its levels are exact.
    static func writeSound(_ fixture: Fixture) throws {
        let format = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 2, interleaved: true)!
        let file = try AVAudioFile(forWriting: fixture.url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
        let count = Int(fixture.seconds * 48_000)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count))!
        buffer.frameLength = AVAudioFrameCount(count)
        let data = samples(fixture.sound!, from: 0, count: count)
        data.withUnsafeBufferPointer { buffer.int16ChannelData![0].update(from: $0.baseAddress!, count: data.count) }
        try file.write(from: buffer)
    }

    static func writeStill(_ fixture: Fixture) throws {
        let context = bitmap(fixture.size)
        drawFrame(0, color: fixture.color, size: fixture.size, into: context)
        let destination = CGImageDestinationCreateWithURL(fixture.url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, context.makeImage()!, nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}

/// An image's pixels as sRGB bytes, for sampling.
struct Pixels {
    let width: Int, height: Int
    private let bytes: [UInt8]

    init(_ image: CGImage) {
        let width = image.width, height = image.height
        self.width = width
        self.height = height
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        bytes.withUnsafeMutableBytes { raw in
            let context = CGContext(data: raw.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        self.bytes = bytes
    }

    /// The colour at (x, y), top-left origin.
    func color(x: Int, y: Int) -> RGB {
        let x = min(max(0, x), width - 1), y = min(max(0, y), height - 1)
        let offset = (y * width + x) * 4
        return RGB(r: Int(bytes[offset]), g: Int(bytes[offset + 1]), b: Int(bytes[offset + 2]))
    }
}

extension RGB {
    var luma: Int { (r * 299 + g * 587 + b * 114) / 1000 }
}
