import AVFoundation
import Speech
import SwiftUI
import UIKit
import CatalogCore

/// A text that dictation writes into: the chat composer, or (later) a note
/// editor. Offsets count `Character`s.
@MainActor protocol DictationTarget: AnyObject {
    var dictationText: String { get }
    /// The selection or cursor, nil if the field isn't being edited (dictation goes at the end).
    var dictationSelection: Range<Int>? { get }
    func setDictationText(_ text: String, cursor: Int)
    func submitDictation()
}

/// What dictation needs from the app, so tests and screenshots can swap
/// the microphone and the recognizer.
struct DictationServices {
    var makeEngine: @MainActor (DictationSettings) async throws -> SpeechEngine
    var makeSource: @MainActor () -> DictationAudioSource
    /// Whether to ask for microphone and speech permission (not for scripted runs).
    var needsPermission = true
    /// Agent, file and folder names for the vocabulary.
    var folderTerms: @MainActor () async -> (agents: [String], files: [String]) = { ([], []) }
    var apiKey: @MainActor () -> (@Sendable () -> String?)? = { nil }
    var cleanupStreaming: MessagesStreaming = URLSessionMessagesStreaming()
    /// Forces the denied state (screenshots).
    var forceDenied = false
    /// Timing and transcript lines (test mode `-dictation-log`).
    var log: ((String) -> Void)?

    static let live = DictationServices(
        makeEngine: { settings in try await AnalyzerEngine.make(favorVocabulary: settings.engine == .vocabulary) },
        makeSource: { MicrophoneSource() })
}

/// One dictation into one target: permissions, the model download, audio
/// in, transcript out, and the cleanup pass. The composer's mic button and
/// the voice sheet both drive the same controller.
@MainActor @Observable
final class DictationController {
    enum Phase: Equatable {
        case idle
        case requestingPermission
        /// Installing the language model (download progress 0…1).
        case preparing(Double)
        case listening
        case finishing
        case cleaning
        case denied
        case failed(String)

        var isActive: Bool {
            switch self {
            case .requestingPermission, .preparing, .listening, .finishing, .cleaning: true
            default: false
            }
        }
    }

    enum Mode { case toggle, hold }

    /// The last cleanup, for "Revert to raw" (while the text is still as cleaned).
    struct Cleanup: Equatable {
        var raw: String
        var cleaned: String
        var showingRaw = false
    }

    private(set) var phase: Phase = .idle
    private(set) var mode: Mode = .toggle
    private(set) var reducer = TranscriptReducer()
    /// Everything finalized this session (across the user's edits), for the voice sheet.
    private(set) var sessionText = ""
    private(set) var levels = AudioLevel(capacity: 48)
    private(set) var startedAt: Date?
    private(set) var cleanup: Cleanup?
    /// A short note under the composer (interruptions, a skipped cleanup); clears itself.
    private(set) var notice: String? {
        didSet {
            guard let notice, notice != oldValue else { return }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(8))
                if self?.notice == notice { self?.notice = nil }
            }
        }
    }
    var showVoiceSheet = false
    /// Send when this dictation stops (the setting, or the voice sheet's Send).
    var sendOnStop = false
    private(set) var engineSummary = ""
    /// Time from the first audio to the first transcript text, for the log.
    private(set) var firstTextLatency: Duration?

    let settings: DictationSettings
    let services: DictationServices
    private weak var target: DictationTarget?
    private var insertion = DictationInsertion(text: "")
    private var originalText = ""
    private var originalCursor = 0
    private var lastWritten: String?
    private var edited = false
    private var corrector = VocabularyCorrector(terms: [])
    private var vocabulary: [String] = []
    private var engine: SpeechEngine?
    private var source: DictationAudioSource?
    private var relay: AudioRelay?
    private var updatesTask: Task<Void, Never>?
    private var session: Task<Void, Never>?
    private var observers: [NSObjectProtocol] = []
    private var cancelled = false
    private var stopRequested = false
    private var engineStarted = false
    private var stopAt: Date?
    private static var preparedEngines = Set<String>()

    init(settings: DictationSettings, services: DictationServices) {
        self.settings = settings
        self.services = services
        if services.forceDenied { phase = .denied }
    }

    var isListening: Bool { phase == .listening }
    var volatileText: String { reducer.volatile }
    var elapsed: TimeInterval { startedAt.map { Date().timeIntervalSince($0) } ?? 0 }

    // MARK: Start, stop, cancel

    func toggle(target: DictationTarget) {
        if phase.isActive { stop() } else { start(target: target, mode: .toggle) }
    }

    func start(target: DictationTarget, mode: Mode) {
        guard !phase.isActive else {
            self.mode = mode
            return
        }
        DictationController.active?.stop()
        DictationController.active = self
        self.target = target
        self.mode = mode
        cancelled = false
        stopRequested = false
        stopAt = nil
        engineStarted = false
        notice = nil
        cleanup = nil
        reducer = TranscriptReducer()
        sessionText = ""
        levels.reset()
        firstTextLatency = nil
        sendOnStop = settings.sendWhenStopped
        originalText = target.dictationText
        let selection = target.dictationSelection
        originalCursor = selection?.upperBound ?? originalText.count
        insertion = DictationInsertion(text: originalText, selection: selection)
        lastWritten = originalText
        edited = false
        Haptics.start()
        session = Task { await run() }
    }

    /// Finish: settle the last words, clean up if enabled, send if asked.
    func stop(send: Bool? = nil) {
        if let send { sendOnStop = send }
        switch phase {
        case .requestingPermission:
            cancel()
            return
        case .preparing, .listening:
            break
        default:
            return
        }
        stopRequested = true
        stopAt = Date()
        phase = .finishing
        Haptics.stop()
        source?.stop()
        if engineStarted, let engine { Task { await engine.finish() } }
    }

    /// Discard this dictation: the text goes back to what it was.
    func cancel() {
        guard phase.isActive else {
            showVoiceSheet = false
            return
        }
        cancelled = true
        Haptics.cancel()
        source?.stop()
        let engine = engine
        Task { await engine?.cancel() }
        session?.cancel()
        // Put the text back, unless the user typed meanwhile (keep their typing then).
        if let target, !edited, target.dictationText == lastWritten {
            target.setDictationText(originalText, cursor: min(originalCursor, originalText.count))
        }
        finishSession()
        phase = .idle
        showVoiceSheet = false
    }

    /// Whether the text is still as the cleanup left it (so it can be reverted).
    func canRevert(in target: DictationTarget) -> Bool {
        cleanup != nil && target === self.target && target.dictationText == lastWritten
    }

    func revertCleanup() {
        guard var cleanup, let target, target.dictationText == lastWritten else { return }
        cleanup.showingRaw.toggle()
        write(cleanup.showingRaw ? cleanup.raw : cleanup.cleaned, to: target)
        self.cleanup = cleanup
    }

    func dismissDenied() {
        if phase == .denied || phase.isFailure { phase = .idle }
    }

    // MARK: The session

    private func run() async {
        defer { if DictationController.active === self, !phase.isActive { DictationController.active = nil } }
        if services.needsPermission {
            phase = .requestingPermission
            guard await DictationPermission.request() else {
                Haptics.cancel()
                phase = .denied
                return
            }
        }
        guard !cancelled else { return }
        do {
            phase = .preparing(0)
            async let terms = services.folderTerms()
            let engine = try await services.makeEngine(settings)
            self.engine = engine
            engineSummary = engine.summary
            services.log?("engine \(engine.summary)")
            if !Self.preparedEngines.contains(engine.summary) {
                try await engine.prepare { progress in Task { @MainActor in
                    if case .preparing = self.phase { self.phase = .preparing(progress) }
                } }
                Self.preparedEngines.insert(engine.summary)
            }
            let folder = await terms
            vocabulary = DictationVocabulary.terms(userWords: settings.words,
                                                   agentNames: settings.useFolderNames ? folder.agents : [],
                                                   fileNames: settings.useFolderNames ? folder.files : [])
            corrector = VocabularyCorrector(terms: vocabulary)
            guard !cancelled else { return }
            if stopRequested {
                // Released before the model was ready and nothing was heard.
                finishSession()
                phase = .idle
                return
            }

            // Listen first, recognize as soon as the model is up: early words are buffered.
            let relay = AudioRelay { [weak self] level in self?.levels.push(level) }
            self.relay = relay
            let source = services.makeSource()
            self.source = source
            let firstAudio = ContinuousClock.now
            try source.start(onBuffer: { relay.push($0) }, onEnd: { [weak self] error in
                Task { @MainActor in self?.sourceEnded(error) }
            })
            observeAudioSession()
            let updates = try await engine.start(vocabulary: vocabulary)
            relay.attach(engine)
            engineStarted = true
            guard !cancelled else { return }
            if stopRequested {
                // Released while the model loaded: recognize what was buffered, then finish.
                source.stop()
                Task { await engine.finish() }
            } else {
                phase = .listening
            }
            startedAt = Date()
            for try await update in updates {
                guard !cancelled else { return }
                if firstTextLatency == nil {
                    firstTextLatency = ContinuousClock.now - firstAudio
                    services.log?("first text after \(firstTextLatency!.formatted(.units(allowed: [.milliseconds])))")
                }
                if case .final(let text, let start, let end) = update {
                    services.log?(String(format: "final %.2f–%.2f at %.2f s: ", start, end, Date().timeIntervalSince(startedAt ?? Date())) + text)
                }
                apply(update)
            }
            guard !cancelled else { return }
            await finalize()
        } catch {
            guard !cancelled else { return }
            source?.stop()
            commitVolatile()
            finishSession()
            phase = .failed((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
            services.log?("failed: \(error)")
            Haptics.cancel()
        }
    }

    private func apply(_ update: TranscriptUpdate) {
        guard let target else { return }
        let corrected: TranscriptUpdate
        switch update {
        case .final(let text, let start, let end): corrected = .final(corrector.correct(text), start: start, end: end)
        case .volatile(let text, let start): corrected = .volatile(corrector.correct(text), start: start)
        }
        rebaseIfEdited(target)
        let before = reducer.finalized
        reducer.apply(corrected)
        committed(since: before, to: target)
    }

    private func commitVolatile() {
        guard let target else { return }
        rebaseIfEdited(target)
        let before = reducer.finalized
        reducer.commitVolatile()
        committed(since: before, to: target)
    }

    private func committed(since before: String, to target: DictationTarget) {
        guard reducer.finalized != before else { return }
        let piece = String(reducer.finalized.dropFirst(before.count)).trimmingCharacters(in: .whitespaces)
        sessionText = TranscriptReducer.join(sessionText, piece)
        write(reducer.finalized, to: target)
    }

    /// If the user changed the text since dictation last wrote it, what was
    /// dictated stays where it is and later words go at the user's cursor.
    private func rebaseIfEdited(_ target: DictationTarget) {
        guard let lastWritten, target.dictationText != lastWritten else { return }
        edited = true
        insertion = DictationInsertion(text: target.dictationText, selection: target.dictationSelection)
        let volatile = reducer.volatile
        reducer = TranscriptReducer()
        if !volatile.isEmpty { reducer.apply(.volatile(volatile)) }
        self.lastWritten = target.dictationText
    }

    /// Writes the dictation into the target at its anchor, cursor after it.
    private func write(_ dictated: String, to target: DictationTarget) {
        let composition = insertion.compose(dictated)
        lastWritten = composition.text
        target.setDictationText(composition.text, cursor: composition.dictated.upperBound)
    }

    private func finalize() async {
        source?.stop()
        commitVolatile()
        if let stopAt { services.log?(String(format: "settled %.2f s after stop", Date().timeIntervalSince(stopAt))) }
        services.log?("transcript: \(reducer.finalized)")
        finishSession()
        if settings.cleanup, !edited, !reducer.finalized.isEmpty, let key = services.apiKey(), let target {
            phase = .cleaning
            let raw = reducer.finalized
            let pass = DictationCleanup(apiKey: key, streaming: services.cleanupStreaming)
            let outcome = await pass.clean(raw, vocabulary: vocabulary)
            if case .cleaned(let text) = outcome, target.dictationText == lastWritten, !cancelled {
                cleanup = Cleanup(raw: raw, cleaned: text)
                write(text, to: target)
            } else if case .kept(_, let failure) = outcome, failure != .tooShort {
                notice = "Cleanup skipped: \(Self.describe(failure))"
            }
        }
        guard !cancelled else { return }
        phase = .idle
        let send = sendOnStop
        showVoiceSheet = false
        if send, let target, !target.dictationText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            target.submitDictation()
            cleanup = nil
        }
    }

    private func sourceEnded(_ error: Error?) {
        // A file ran out (tests), or the microphone failed: finish with what was heard.
        if phase == .listening || phase.isPreparing {
            if let error { notice = error.localizedDescription }
            stop()
        }
    }

    private func finishSession() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        relay?.detach()
        relay = nil
        source = nil
        engine = nil
        startedAt = nil
        levels.reset()
    }

    // MARK: Interruptions

    /// A call, Siri or an alarm takes the audio session; the app going to
    /// the background (or the screen locking) does the same. Stop and keep
    /// the text in all of them.
    private func observeAudioSession() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
            guard type == .began else { return }
            MainActor.assumeIsolated {
                self?.notice = "Stopped for an interruption. Your text is kept."
                self?.stop(send: false)
            }
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.notice = "Audio was reset. Your text is kept."
                self?.stop(send: false)
            }
        })
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.stop(send: false) }
        })
    }

    static func describe(_ failure: DictationCleanup.Failure) -> String {
        switch failure {
        case .needsKey: "add an API key in Settings."
        case .tooShort: "too short."
        case .timedOut: "Claude took too long."
        case .refused: "Claude declined."
        case .implausible: "the result didn’t match what you said."
        case .failed(let message): message
        }
    }

    /// The dictation in progress anywhere (one microphone).
    private static weak var active: DictationController?
}

extension DictationController.Phase {
    var progress: Double {
        if case .preparing(let value) = self { return value }
        return 0
    }
    var isPreparing: Bool {
        if case .preparing = self { return true }
        return false
    }
    var isFailure: Bool {
        if case .failed = self { return true }
        return false
    }
}

/// Hands audio from the source's thread to the engine, holding buffers
/// until the engine is ready (so the first words aren't lost while the
/// model loads), and reports levels to the main actor about 30 times a second.
final class AudioRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var engine: SpeechEngine?
    private var pending: [AVAudioPCMBuffer] = []
    private var pendingFrames: AVAudioFramePosition = 0
    private var lastLevel = Date.distantPast
    private var detached = false
    private let onLevel: @MainActor (Float) -> Void

    init(onLevel: @escaping @MainActor (Float) -> Void) { self.onLevel = onLevel }

    func push(_ buffer: AVAudioPCMBuffer) {
        let level = BufferLevel.level(of: buffer)
        lock.lock()
        if detached { lock.unlock(); return }
        if let engine {
            lock.unlock()
            engine.append(buffer)
        } else {
            // At most 30 s of pre-roll.
            if pendingFrames < AVAudioFramePosition(buffer.format.sampleRate * 30), let copy = buffer.copy() as? AVAudioPCMBuffer {
                pending.append(copy)
                pendingFrames += AVAudioFramePosition(buffer.frameLength)
            }
            lock.unlock()
        }
        let now = Date()
        lock.lock()
        let due = now.timeIntervalSince(lastLevel) > 1.0 / 30
        if due { lastLevel = now }
        lock.unlock()
        if due {
            let onLevel = self.onLevel
            Task { @MainActor in onLevel(level) }
        }
    }

    func attach(_ engine: SpeechEngine) {
        lock.lock()
        let buffered = pending
        pending = []
        pendingFrames = 0
        self.engine = engine
        lock.unlock()
        buffered.forEach(engine.append)
    }

    func detach() {
        lock.withLock {
            detached = true
            engine = nil
            pending = []
        }
    }
}

/// Microphone and speech recognition permission, asked at first use.
enum DictationPermission {
    static var isDenied: Bool {
        AVAudioApplication.shared.recordPermission == .denied
            || [.denied, .restricted].contains(SFSpeechRecognizer.authorizationStatus())
    }

    static func request() async -> Bool {
        let microphone: Bool
        switch AVAudioApplication.shared.recordPermission {
        case .granted: microphone = true
        case .denied: microphone = false
        default: microphone = await AVAudioApplication.requestRecordPermission()
        }
        guard microphone else { return false }
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return true
        case .notDetermined:
            let status = await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
            }
            return status == .authorized
        default: return false
        }
    }
}

enum Haptics {
    static func start() { UIImpactFeedbackGenerator(style: .medium).impactOccurred() }
    static func stop() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
    static func cancel() { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
}
