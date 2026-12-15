import AVFoundation
import Speech
import CatalogCore

/// Turns audio into transcript updates. `AnalyzerEngine` is the real one
/// (on-device `SpeechAnalyzer`); `ScriptedSpeechEngine` stands in for
/// screenshots and UI tests.
protocol SpeechEngine: AnyObject, Sendable {
    /// What's running, for Settings and logs ("SpeechTranscriber en_US").
    var summary: String { get }
    /// Installs the language model if needed, reporting download progress (0…1).
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    /// Starts a recognition; updates arrive in order until `finish` or `cancel`.
    func start(vocabulary: [String]) async throws -> AsyncThrowingStream<TranscriptUpdate, Error>
    /// Feeds audio in any format. Safe from the audio thread.
    func append(_ buffer: AVAudioPCMBuffer)
    /// No more audio: settle the remaining text, then end the stream.
    func finish() async
    /// Drop everything and end the stream.
    func cancel() async
}

enum SpeechEngineError: LocalizedError {
    case unsupportedLanguage(String)
    case unavailable

    var errorDescription: String? {
        switch self {
        case .unsupportedLanguage(let name): "On-device dictation doesn’t support \(name) yet."
        case .unavailable: "On-device speech recognition isn’t available on this device."
        }
    }
}

/// On-device recognition with iOS 26's `SpeechAnalyzer`.
///
/// Two modules, chosen in `make`: `SpeechTranscriber` (Apple's long-form
/// model, the default: punctuated, best on long conversational speech; it
/// ignores contextual strings) or `DictationTranscriber` (the system
/// dictation model, which honors `AnalysisContext.contextualStrings`, and
/// the fallback where `SpeechTranscriber` isn't available). Both run fully
/// on device once their language asset is installed through
/// `AssetInventory`; there is no length limit and pauses don't end it.
final class AnalyzerEngine: SpeechEngine, @unchecked Sendable {
    enum Module { case speech, dictation }

    let module: Module
    let locale: Locale
    /// Pass the vocabulary as contextual strings (DictationTranscriber only).
    /// Measured on iOS 26.2 and macOS 26: with contextual strings the
    /// dictation model stops punctuating, so this is only on when the user
    /// chose "Favor My Vocabulary".
    let useContext: Bool
    private let lock = NSLock()
    private var analyzer: SpeechAnalyzer?
    private var transcriberModule: (any SpeechModule)?
    private var input: AsyncStream<AnalyzerInput>.Continuation?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var resultsTask: Task<Void, Never>?

    var summary: String {
        "\(module == .speech ? "SpeechTranscriber" : "DictationTranscriber") \(locale.identifier)\(useContext ? " + vocabulary" : "")"
    }

    private init(module: Module, locale: Locale, useContext: Bool) {
        self.module = module
        self.locale = locale
        self.useContext = useContext
    }

    /// The best engine for `preferred` (the user's language) and the setting.
    static func make(preferred: Locale = .current, favorVocabulary: Bool) async throws -> AnalyzerEngine {
        if !favorVocabulary, SpeechTranscriber.isAvailable,
           let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
            return AnalyzerEngine(module: .speech, locale: locale, useContext: false)
        }
        if let locale = await DictationTranscriber.supportedLocale(equivalentTo: preferred) {
            return AnalyzerEngine(module: .dictation, locale: locale, useContext: favorVocabulary)
        }
        // The vocabulary engine may lack the language where the long-form one has it.
        if SpeechTranscriber.isAvailable, let locale = await SpeechTranscriber.supportedLocale(equivalentTo: preferred) {
            return AnalyzerEngine(module: .speech, locale: locale, useContext: false)
        }
        throw SpeechEngineError.unsupportedLanguage(preferred.localizedString(forIdentifier: preferred.identifier) ?? preferred.identifier)
    }

    private func makeModule() -> any SpeechModule {
        switch module {
        case .speech:
            SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults],
                              attributeOptions: [.audioTimeRange])
        case .dictation:
            DictationTranscriber(locale: locale, contentHints: [], transcriptionOptions: [.punctuation],
                                 reportingOptions: [.volatileResults, .frequentFinalization], attributeOptions: [.audioTimeRange])
        }
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        let module = makeModule()
        if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
            let observation = request.progress.observe(\.fractionCompleted, options: [.initial, .new]) { item, _ in
                progress(item.fractionCompleted)
            }
            defer { observation.invalidate() }
            try await request.downloadAndInstall()
        }
        progress(1)
    }

    func start(vocabulary: [String]) async throws -> AsyncThrowingStream<TranscriptUpdate, Error> {
        let module = makeModule()
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .lingering))
        if module is DictationTranscriber, useContext, !vocabulary.isEmpty {
            let context = AnalysisContext()
            context.contextualStrings[.general] = vocabulary
            try await analyzer.setContext(context)
        }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SpeechEngineError.unavailable
        }
        try await analyzer.prepareToAnalyze(in: format)
        let (inputs, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        lock.withLock {
            self.analyzer = analyzer
            self.transcriberModule = module
            self.input = continuation
            self.format = format
            self.converter = nil
        }
        try await analyzer.start(inputSequence: inputs)

        let (updates, output) = AsyncThrowingStream<TranscriptUpdate, Error>.makeStream()
        resultsTask = Task {
            do {
                if let transcriber = module as? SpeechTranscriber {
                    for try await result in transcriber.results {
                        output.yield(Self.update(text: result.text, range: result.range, isFinal: result.isFinal))
                    }
                } else if let transcriber = module as? DictationTranscriber {
                    for try await result in transcriber.results {
                        output.yield(Self.update(text: result.text, range: result.range, isFinal: result.isFinal))
                    }
                }
                output.finish()
            } catch {
                output.finish(throwing: error)
            }
        }
        return updates
    }

    private static func update(text: AttributedString, range: CMTimeRange, isFinal: Bool) -> TranscriptUpdate {
        let string = String(text.characters)
        let start = range.start.isNumeric ? range.start.seconds : 0
        let end = range.end.isNumeric ? range.end.seconds : .infinity
        return isFinal ? .final(string, start: start, end: end) : .volatile(string, start: start)
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let input, let format else { return }
        if buffer.format == format {
            input.yield(AnalyzerInput(buffer: buffer))
            return
        }
        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
            converter?.primeMethod = .none
        }
        guard let converter else { return }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let converted = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var consumed = false
        var error: NSError?
        converter.convert(to: converted, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if error == nil, converted.frameLength > 0 { input.yield(AnalyzerInput(buffer: converted)) }
    }

    func finish() async {
        let (analyzer, input) = lock.withLock { (self.analyzer, self.input) }
        input?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        await resultsTask?.value
        clear()
    }

    func cancel() async {
        let (analyzer, input) = lock.withLock { (self.analyzer, self.input) }
        input?.finish()
        await analyzer?.cancelAndFinishNow()
        resultsTask?.cancel()
        clear()
    }

    private func clear() {
        lock.withLock {
            analyzer = nil
            input = nil
            converter = nil
            transcriberModule = nil
        }
    }
}

/// A stand-in engine that "hears" a script: phrases grow word by word as
/// volatile results and are then finalized. Used by `-dictation-demo` and
/// UI tests (the simulator's microphone can't be relied on).
final class ScriptedSpeechEngine: SpeechEngine, @unchecked Sendable {
    let phrases: [String]
    /// Leave the last phrase volatile and keep listening (for screenshots).
    let holdLast: Bool
    let wordDelay: Duration
    private var task: Task<Void, Never>?
    private var continuation: AsyncThrowingStream<TranscriptUpdate, Error>.Continuation?
    private var heldPhrase: String?

    var summary: String { "Scripted" }

    init(phrases: [String], holdLast: Bool = false, wordDelay: Duration = .milliseconds(120)) {
        self.phrases = phrases
        self.holdLast = holdLast
        self.wordDelay = wordDelay
    }

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws { progress(1) }

    func start(vocabulary: [String]) async throws -> AsyncThrowingStream<TranscriptUpdate, Error> {
        let (stream, continuation) = AsyncThrowingStream<TranscriptUpdate, Error>.makeStream()
        self.continuation = continuation
        let phrases = self.phrases, holdLast = self.holdLast, delay = wordDelay
        task = Task { [weak self] in
            for (index, phrase) in phrases.enumerated() {
                let words = phrase.split(separator: " ")
                for count in 1...max(words.count, 1) {
                    if Task.isCancelled { return }
                    continuation.yield(.volatile(words.prefix(count).joined(separator: " "), start: Double(index)))
                    try? await Task.sleep(for: delay)
                }
                if holdLast, index == phrases.count - 1 {
                    self?.heldPhrase = phrase
                    return
                }
                continuation.yield(.final(phrase, start: Double(index), end: Double(index) + 1))
            }
        }
        return stream
    }

    func append(_ buffer: AVAudioPCMBuffer) {}

    func finish() async {
        task?.cancel()
        if let heldPhrase { continuation?.yield(.final(heldPhrase, start: Double(phrases.count - 1), end: .infinity)) }
        continuation?.finish()
    }

    func cancel() async {
        task?.cancel()
        continuation?.finish()
    }
}
