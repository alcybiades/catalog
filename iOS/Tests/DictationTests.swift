import AVFoundation
import Speech
import Foundation
import Testing
import CatalogCore
@testable import CatalogiOS

/// The dictation pipeline in the app: audio source → engine → reducer →
/// target, with a scripted engine (deterministic) and, once, the real
/// on-device recognizer on synthesized speech.
@MainActor @Suite(.serialized) struct DictationTests {
    final class Target: DictationTarget {
        var text: String
        var selection: Range<Int>?
        var submitted: [String] = []

        init(_ text: String = "", selection: Range<Int>? = nil) {
            self.text = text
            self.selection = selection
        }

        var dictationText: String { text }
        var dictationSelection: Range<Int>? { selection }
        func setDictationText(_ text: String, cursor: Int) {
            self.text = text
            selection = cursor..<cursor
        }
        func submitDictation() { submitted.append(text) }
    }

    static func settings() -> DictationSettings {
        DictationSettings(defaults: UserDefaults(suiteName: "dictation-tests-\(UUID().uuidString)")!)
    }

    static func scripted(_ phrases: [String], settings: DictationSettings? = nil, hold: Bool = false,
                         delay: Duration = .milliseconds(5), cleanup: MessagesStreaming? = nil) -> DictationController {
        var services = DictationServices(makeEngine: { _ in ScriptedSpeechEngine(phrases: phrases, holdLast: hold, wordDelay: delay) },
                                         makeSource: { SilentSource() })
        services.needsPermission = false
        if let cleanup {
            services.apiKey = { { "placeholder" } }
            services.cleanupStreaming = cleanup
        }
        return DictationController(settings: settings ?? Self.settings(), services: services)
    }

    func waitUntil(_ seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            guard Date() < deadline else { Issue.record("timed out"); return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test func dictatesAtTheCursor() async throws {
        let target = Target("Ask to review.", selection: 3..<3)
        let controller = Self.scripted(["Starchild"])
        controller.start(target: target, mode: .toggle)
        try await waitUntil { target.text.contains("Starchild") }
        #expect(controller.isListening)
        controller.stop()
        try await waitUntil { controller.phase == .idle }
        #expect(target.text == "Ask Starchild to review.")
        #expect(target.selection == 13..<13)
        #expect(target.submitted.isEmpty)
    }

    @Test func volatileTextStaysOutOfTheFieldUntilFinal() async throws {
        let target = Target()
        let controller = Self.scripted(["One two three four"], hold: true, delay: .milliseconds(30))
        controller.start(target: target, mode: .toggle)
        try await waitUntil { controller.volatileText == "One two three four" }
        #expect(target.text == "")
        controller.stop()
        try await waitUntil { controller.phase == .idle }
        #expect(target.text == "One two three four")
        #expect(controller.volatileText.isEmpty)
    }

    @Test func cancelRestoresTheText() async throws {
        let target = Target("Draft", selection: 5..<5)
        let controller = Self.scripted(["more words here"])
        controller.start(target: target, mode: .hold)
        try await waitUntil { target.text.contains("more") }
        controller.cancel()
        #expect(target.text == "Draft")
        #expect(controller.phase == .idle)
    }

    @Test func typingDuringDictationKeepsBothAndMovesTheInsertionPoint() async throws {
        let target = Target()
        let controller = Self.scripted(["First part.", "Second part."], delay: .milliseconds(60))
        controller.start(target: target, mode: .toggle)
        try await waitUntil { target.text == "First part." }
        // The user types meanwhile, then puts the cursor at the start.
        target.text = "Typed. First part."
        target.selection = 0..<0
        try await waitUntil { target.text.contains("Second") }
        controller.stop()
        try await waitUntil { controller.phase == .idle }
        #expect(target.text == "Second part. Typed. First part.")
        // Cancel after an edit keeps the user's typing.
        let other = Target()
        let second = Self.scripted(["Alpha.", "Beta gamma delta."], delay: .milliseconds(60))
        second.start(target: other, mode: .toggle)
        try await waitUntil { other.text == "Alpha." }
        other.text = "Alpha. mine"
        second.cancel()
        #expect(other.text == "Alpha. mine")
    }

    @Test func vocabularyFixesFinalText() async throws {
        let settings = Self.settings()
        settings.addWords("Krea Bots, Starchild")
        #expect(settings.words == ["Krea Bots", "Starchild"])
        let target = Target()
        let controller = Self.scripted(["open the creed bots folder"], settings: settings)
        controller.start(target: target, mode: .toggle)
        try await waitUntil { target.text.contains("folder") }
        controller.stop()
        try await waitUntil { controller.phase == .idle }
        #expect(target.text == "Open the Krea Bots folder")
    }

    @Test func sendWhenStopped() async throws {
        let settings = Self.settings()
        settings.sendWhenStopped = true
        let target = Target()
        let controller = Self.scripted(["Ship it."], settings: settings)
        controller.start(target: target, mode: .hold)
        try await waitUntil { target.text == "Ship it." }
        controller.stop()
        try await waitUntil { !target.submitted.isEmpty }
        #expect(target.submitted == ["Ship it."])
        // The voice sheet's Done overrides it for one dictation.
        let other = Target()
        let again = Self.scripted(["Not yet."], settings: settings)
        again.start(target: other, mode: .toggle)
        try await waitUntil { other.text == "Not yet." }
        again.stop(send: false)
        try await waitUntil { again.phase == .idle }
        #expect(other.submitted.isEmpty)
    }

    @Test func cleanupReplacesTheDictationAndReverts() async throws {
        let settings = Self.settings()
        settings.cleanup = true
        let raw = "um so we we should ship it on Friday I think"
        let cleaned = "So we should ship it on Friday, I think."
        let target = Target("Note:")
        let controller = Self.scripted([raw], settings: settings, cleanup: StubStreaming(.reply(cleaned)))
        controller.start(target: target, mode: .toggle)
        try await waitUntil { target.text.contains("Friday") }
        controller.stop()
        try await waitUntil { controller.phase == .idle }
        #expect(target.text == "Note: " + cleaned)
        #expect(controller.cleanup == .init(raw: raw, cleaned: cleaned))
        controller.revertCleanup()
        #expect(target.text == "Note: " + raw)
        controller.revertCleanup()
        #expect(target.text == "Note: " + cleaned)
    }

    @Test func cleanupFailureKeepsTheRawText() async throws {
        let settings = Self.settings()
        settings.cleanup = true
        let target = Target()
        let controller = Self.scripted(["this is what I said out loud"], settings: settings, cleanup: StubStreaming(.status(529, "{}")))
        controller.start(target: target, mode: .toggle)
        try await waitUntil { target.text.contains("loud") }
        controller.stop()
        try await waitUntil { controller.phase == .idle }
        #expect(target.text == "This is what I said out loud")
        #expect(controller.cleanup == nil)
        #expect(controller.notice?.hasPrefix("Cleanup skipped") == true)
    }

    @Test func cleanupNeedsAKey() async throws {
        let settings = Self.settings()
        settings.cleanup = true
        let target = Target()
        let controller = Self.scripted(["no key means no network call here"], settings: settings)
        controller.start(target: target, mode: .toggle)
        try await waitUntil { target.text.contains("here") }
        controller.stop()
        try await waitUntil { controller.phase == .idle }
        #expect(target.text == "No key means no network call here")
        #expect(controller.cleanup == nil)
    }

    @Test func composerInputIsADictationTarget() {
        let input = ComposerInput()
        input.draft = "Hello world"
        #expect(input.dictationSelection == nil)
        input.setDictationText("Hello there world", cursor: 11)
        #expect(input.draft == "Hello there world")
        #expect(input.dictationSelection == 11..<11)
    }

    /// The real recognizer (on device, in the simulator) on speech
    /// synthesized here, through the same file source the app's
    /// `-dictation-audio` flag uses.
    @Test(.timeLimit(.minutes(3))) func recognizesSynthesizedSpeech() async throws {
        let sentence = "Please open the notes folder and summarize the three open tasks for the team."
        let url = try await Self.synthesize(sentence)
        let engine = try await AnalyzerEngine.make(preferred: Locale(identifier: "en-US"), favorVocabulary: false)
        var services = DictationServices(makeEngine: { _ in engine }, makeSource: { FileAudioSource(url: url) })
        services.needsPermission = false
        var lines: [String] = []
        services.log = { lines.append($0) }
        let controller = DictationController(settings: Self.settings(), services: services)
        let target = Target()
        let started = Date()
        controller.start(target: target, mode: .toggle)
        // The file source ends by itself and the dictation finishes.
        try await waitUntil(150) { controller.phase.isFailure || (controller.phase == .idle && !target.text.isEmpty) }
        let words = Set(target.text.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
        print("dictation (\(engine.summary); SpeechTranscriber.isAvailable \(SpeechTranscriber.isAvailable)) in \(Date().timeIntervalSince(started)) s: \(target.text) | \(lines)")
        #expect(controller.phase == .idle)
        #expect(["open", "notes", "folder", "summarize", "tasks", "team"].filter(words.contains).count >= 5)
    }

    /// Speech from AVSpeechSynthesizer, written to a temporary file.
    static func synthesize(_ text: String) async throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("speech-\(UUID().uuidString).caf")
        let synthesizer = AVSpeechSynthesizer()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        final class Writer: @unchecked Sendable { var file: AVAudioFile? }
        let writer = Writer()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var finished = false
            synthesizer.write(utterance) { buffer in
                guard let pcm = buffer as? AVAudioPCMBuffer else { return }
                if pcm.frameLength == 0 {
                    if !finished { finished = true; continuation.resume() }
                    return
                }
                do {
                    if writer.file == nil {
                        writer.file = try AVAudioFile(forWriting: url, settings: pcm.format.settings,
                                                      commonFormat: pcm.format.commonFormat, interleaved: pcm.format.isInterleaved)
                    }
                    try writer.file?.write(from: pcm)
                } catch {
                    if !finished { finished = true; continuation.resume(throwing: error) }
                }
            }
        }
        writer.file = nil
        _ = synthesizer
        guard FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileNoSuchFile) }
        return url
    }
}
