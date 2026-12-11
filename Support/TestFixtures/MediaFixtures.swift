import AVFoundation
import CoreVideo

/// Test fixtures written on the fly (nothing binary is committed): a short
/// H.264 movie that is black until `blackUntil` seconds and then `color`,
/// optionally stored sideways like phone footage, and a tone that swells.

/// Writes a movie and waits for it; false if AVAssetWriter failed.
@discardableResult
func writeFixtureMovie(_ url: URL, width: Int = 320, height: Int = 240, seconds: Double = 4, fps: Int32 = 30,
                       blackUntil: Double = 0, color: (r: UInt8, g: UInt8, b: UInt8) = (230, 40, 30),
                       transform: CGAffineTransform = .identity) -> Bool {
    try? FileManager.default.removeItem(at: url)
    guard let writer = try? AVAssetWriter(outputURL: url, fileType: url.pathExtension.lowercased() == "mp4" ? .mp4 : .mov) else { return false }
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
        AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
    ])
    input.transform = transform
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
    ])
    guard writer.canAdd(input) else { return false }
    writer.add(input)
    guard writer.startWriting() else { return false }
    writer.startSession(atSourceTime: .zero)
    let frames = Int(seconds * Double(fps))
    for frame in 0..<frames {
        while !input.isReadyForMoreMediaData { usleep(1000) }
        var buffer: CVPixelBuffer?
        guard let pool = adaptor.pixelBufferPool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess,
              let buffer else { return false }
        CVPixelBufferLockBaseAddress(buffer, [])
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let black = Double(frame) / Double(fps) < blackUntil
        for y in 0..<height {
            let row = base + y * rowBytes
            for x in 0..<width {
                // A light bar sweeps across, so frames differ.
                let bar = !black && abs(x - (frame * 4) % width) < 6
                row[x * 4] = black ? 0 : bar ? 255 : color.b
                row[x * 4 + 1] = black ? 0 : bar ? 255 : color.g
                row[x * 4 + 2] = black ? 0 : bar ? 255 : color.r
                row[x * 4 + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        guard adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(frame), timescale: fps)) else { return false }
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    return writer.status == .completed
}

/// Writes a mono 16-bit WAV (or, by extension, AIFF/CAF) of a 440 Hz tone
/// whose loudness rises from silence to full over `seconds`.
@discardableResult
func writeFixtureTone(_ url: URL, seconds: Double = 2, sampleRate: Double = 44100) -> Bool {
    try? FileManager.default.removeItem(at: url)
    let settings: [String: Any] = [
        AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 1,
        AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: url.pathExtension.lowercased().hasPrefix("aif"),
    ]
    guard let file = try? AVAudioFile(forWriting: url, settings: settings),
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(seconds * sampleRate)),
          let channel = buffer.floatChannelData?[0] else { return false }
    let count = Int(seconds * sampleRate)
    for index in 0..<count {
        let t = Double(index) / sampleRate
        channel[index] = Float(sin(2 * .pi * 440 * t) * (t / seconds) * 0.8)
    }
    buffer.frameLength = AVAudioFrameCount(count)
    return (try? file.write(from: buffer)) != nil
}
