import AVFoundation
import CatalogCore

/// Audio in for dictation: the microphone, or a file (tests and the
/// simulator, which has no dependable microphone). Buffers arrive on an
/// audio thread in whatever format the source has; the speech engine
/// converts them.
protocol DictationAudioSource: AnyObject {
    /// Starts delivering buffers. `onEnd` is called if the source runs out
    /// (a file) or fails; the microphone runs until `stop`.
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) throws
    func stop()
}

enum DictationAudioError: LocalizedError {
    case noInput
    case engine(String)

    var errorDescription: String? {
        switch self {
        case .noInput: "No microphone is available."
        case .engine(let message): "The microphone couldn’t start (\(message))."
        }
    }
}

/// The microphone through `AVAudioEngine`. Configures and activates the
/// audio session (spoken audio; Bluetooth headsets allowed), restarts its
/// tap when the hardware format changes (AirPods connected or removed),
/// and deactivates the session when stopped so other audio resumes.
final class MicrophoneSource: DictationAudioSource {
    private let engine = AVAudioEngine()
    private var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private var onEnd: (@Sendable (Error?) -> Void)?
    private var configurationObserver: NSObjectProtocol?

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) throws {
        self.onBuffer = onBuffer
        self.onEnd = onEnd
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.allowBluetoothHFP, .defaultToSpeaker, .duckOthers])
        try session.setActive(true, options: [])
        try installTapAndStart()
        // The engine stops itself when the route's format changes; reinstall
        // the tap with the new format and carry on.
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, self.onBuffer != nil else { return }
            do { try self.installTapAndStart() } catch { self.onEnd?(error) }
        }
    }

    private func installTapAndStart() throws {
        engine.stop()
        let input = engine.inputNode
        input.removeTap(onBus: 0)
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationAudioError.noInput }
        let deliver = onBuffer
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in deliver?(buffer) }
        engine.prepare()
        do { try engine.start() } catch { throw DictationAudioError.engine(error.localizedDescription) }
    }

    func stop() {
        onBuffer = nil
        if let configurationObserver { NotificationCenter.default.removeObserver(configurationObserver) }
        configurationObserver = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

/// Plays an audio file into dictation in chunks of a tenth of a second,
/// in real time (as a microphone would) or as fast as it reads.
final class FileAudioSource: DictationAudioSource {
    let url: URL
    let realTime: Bool
    private var task: Task<Void, Never>?

    init(url: URL, realTime: Bool = true) {
        self.url = url
        self.realTime = realTime
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let chunk = AVAudioFrameCount(format.sampleRate / 10)
        let realTime = self.realTime
        task = Task.detached(priority: .userInitiated) {
            do {
                while !Task.isCancelled, file.framePosition < file.length {
                    guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { break }
                    try file.read(into: buffer, frameCount: chunk)
                    if buffer.frameLength == 0 { break }
                    onBuffer(buffer)
                    if realTime { try? await Task.sleep(for: .milliseconds(100)) }
                }
                onEnd(nil)
            } catch {
                onEnd(error)
            }
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }
}

/// Measures buffers for the waveform (off the main thread).
enum BufferLevel {
    static func level(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return 0 }
        let samples = UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength))
        return AudioLevel.normalized(rms: AudioLevel.rms(samples))
    }
}
