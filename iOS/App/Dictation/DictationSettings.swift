import Foundation
import CatalogCore

/// Dictation preferences, in the app's defaults (a fresh suite in test mode).
@MainActor @Observable
final class DictationSettings {
    enum Engine: String, CaseIterable, Identifiable {
        /// SpeechTranscriber (Apple's long-form model, punctuated), falling
        /// back to the system dictation model where it isn't available.
        case automatic
        /// DictationTranscriber with the vocabulary as contextual strings.
        case vocabulary

        var id: String { rawValue }
        var title: String {
            switch self {
            case .automatic: "Best Accuracy"
            case .vocabulary: "Favor My Vocabulary"
            }
        }
        var detail: String {
            switch self {
            case .automatic: "Apple’s long-form speech model, with punctuation. Names are fixed after recognition."
            case .vocabulary: "The system dictation model, steered toward your words and names while you speak. Punctuation can be sparser."
            }
        }
    }

    private let defaults: UserDefaults

    /// Sends the message when dictation stops.
    var sendWhenStopped: Bool { didSet { defaults.set(sendWhenStopped, forKey: "dictation.sendWhenStopped") } }
    /// Runs the Claude cleanup pass after dictation (off until the owner decides).
    var cleanup: Bool { didSet { defaults.set(cleanup, forKey: "dictation.cleanup") } }
    var engine: Engine { didSet { defaults.set(engine.rawValue, forKey: "dictation.engine") } }
    /// Whether agent, file and folder names join the vocabulary.
    var useFolderNames: Bool { didSet { defaults.set(useFolderNames, forKey: "dictation.useFolderNames") } }
    /// The user's own words and names, one per entry.
    var words: [String] { didSet { defaults.set(words, forKey: "dictation.words") } }
    /// Tap the mic once to open the large voice view instead of the inline strip.
    var preferVoiceMode: Bool { didSet { defaults.set(preferVoiceMode, forKey: "dictation.preferVoiceMode") } }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        sendWhenStopped = defaults.bool(forKey: "dictation.sendWhenStopped")
        cleanup = defaults.bool(forKey: "dictation.cleanup")
        engine = defaults.string(forKey: "dictation.engine").flatMap(Engine.init(rawValue:)) ?? .automatic
        useFolderNames = defaults.object(forKey: "dictation.useFolderNames") as? Bool ?? true
        words = defaults.stringArray(forKey: "dictation.words") ?? []
        preferVoiceMode = defaults.bool(forKey: "dictation.preferVoiceMode")
    }

    /// Adds a word (or several, comma or newline separated); skips duplicates.
    func addWords(_ text: String) {
        let new = text.split(whereSeparator: { $0 == "," || $0.isNewline })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var updated = words
        for word in new where !updated.contains(where: { $0.caseInsensitiveCompare(word) == .orderedSame }) {
            updated.append(word)
        }
        if updated != words { words = updated }
    }
}
