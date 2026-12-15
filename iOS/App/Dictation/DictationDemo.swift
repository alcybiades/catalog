import AVFoundation
import CatalogCore

/// Test-mode flags for dictation (ignored without `-test-mode`; see docs/ios-dictation.md):
///
///     -dictation-stub              a scripted recognizer instead of the microphone (no permission prompts)
///     -dictation-audio <path>      the real on-device recognizer fed from an audio file instead of the microphone
///     -dictation-demo <state>      start dictating in the open chat: recording, voice, denied, cleaned
///     -dictation-settings          show the dictation settings
///     -dictation-cleanup-stub      cleanup through a canned reply (no network), with a placeholder key
///     -dictation-send-on-stop      turn on "Send when I stop"
///     -dictation-engine automatic|vocabulary   the recognition setting
///     -dictation-words "A, B"      the user's vocabulary list
///     -dictation-log <path>        append timing and transcript lines (engine, first text, final text) to a file
struct DictationDemo {
    enum State: String { case recording, voice, denied, cleaned }

    var stub = false
    var audioFile: URL?
    var state: State?
    var settings = false
    var cleanupStub = false
    var sendOnStop = false
    var logFile: URL?
    var words: [String] = []
    var engine: DictationSettings.Engine?

    static let script = [
        "Hey Starchild, can you open the DaVinci Resolve notes in the Krea Bots folder and pull out the open tasks?",
        "Then draft a short update for the team",
        "and keep it under a hundred words",
    ]

    init(arguments: [String]) {
        guard arguments.contains("-test-mode") else { return }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        stub = arguments.contains("-dictation-stub")
        audioFile = value("-dictation-audio").map { URL(fileURLWithPath: $0) }
        state = value("-dictation-demo").flatMap(State.init(rawValue:))
        settings = arguments.contains("-dictation-settings")
        cleanupStub = arguments.contains("-dictation-cleanup-stub") || state == .cleaned
        sendOnStop = arguments.contains("-dictation-send-on-stop")
        if state != nil, audioFile == nil { stub = true }
        logFile = value("-dictation-log").map { URL(fileURLWithPath: $0) }
        engine = value("-dictation-engine").flatMap(DictationSettings.Engine.init(rawValue:))
        words = value("-dictation-words")?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? []
    }

    @MainActor func configure(_ services: inout DictationServices, settings dictationSettings: DictationSettings) {
        if sendOnStop { dictationSettings.sendWhenStopped = true }
        if !words.isEmpty { dictationSettings.words = words }
        if let engine { dictationSettings.engine = engine }
        if let audioFile {
            services.makeSource = { FileAudioSource(url: audioFile) }
            services.needsPermission = false
        }
        if stub {
            let hold = state == .recording || state == .voice
            let wordDelay: Duration = state == nil ? .milliseconds(60) : .milliseconds(90)
            services.makeEngine = { _ in ScriptedSpeechEngine(phrases: DictationDemo.script, holdLast: hold, wordDelay: wordDelay) }
            services.makeSource = { DemoAudioSource() }
            services.needsPermission = false
        }
        if state == .denied { services.forceDenied = true }
        if let logFile {
            FileManager.default.createFile(atPath: logFile.path, contents: nil)
            services.log = { line in
                guard let handle = try? FileHandle(forWritingTo: logFile) else { return }
                handle.seekToEndOfFile()
                handle.write(Data((line + "\n").utf8))
                try? handle.close()
            }
        }
        if cleanupStub {
            dictationSettings.cleanup = true
            services.apiKey = { { "placeholder-key" } }
            services.cleanupStreaming = CannedCleanup()
        }
    }
}

/// A source that never delivers audio (the scripted engine ignores it).
final class SilentSource: DictationAudioSource {
    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) throws {}
    func stop() {}
}

/// Speech-like tone bursts for the waveform in screenshots (the scripted engine ignores the audio).
final class DemoAudioSource: DictationAudioSource {
    private var task: Task<Void, Never>?

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void, onEnd: @escaping @Sendable (Error?) -> Void) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else { return }
        task = Task.detached {
            var time = 0.0
            while !Task.isCancelled {
                let frames: AVAudioFrameCount = 800
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return }
                buffer.frameLength = frames
                let amplitude = Float(0.003 + 0.12 * pow(abs(sin(time * 2.3)) * abs(sin(time * 7.1 + 1)), 1.5))
                for frame in 0..<Int(frames) {
                    buffer.floatChannelData![0][frame] = amplitude * Float(sin(Double(frame) * 0.17))
                }
                onBuffer(buffer)
                time += 0.05
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    func stop() { task?.cancel() }
}

/// Answers cleanup requests with the demo script cleaned, as a stream.
struct CannedCleanup: MessagesStreaming {
    func send(_ request: URLRequest) async throws -> (status: Int, lines: AsyncThrowingStream<String, Error>) {
        let cleaned = "Hey Starchild, can you open the DaVinci Resolve notes in the Krea Bots folder and pull out the open tasks? "
            + "Then draft a short update for the team, and keep it under a hundred words."
        let delta = try JSONSerialization.data(withJSONObject: ["type": "content_block_delta", "index": 0,
                                                                "delta": ["type": "text_delta", "text": cleaned]])
        let lines = [
            #"data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}"#,
            "data: " + String(decoding: delta, as: UTF8.self),
            #"data: {"type":"message_delta","delta":{"stop_reason":"end_turn"}}"#,
        ]
        try await Task.sleep(for: .milliseconds(400))
        return (200, AsyncThrowingStream { continuation in
            lines.forEach { continuation.yield($0) }
            continuation.finish()
        })
    }
}

