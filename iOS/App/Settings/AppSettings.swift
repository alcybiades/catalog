import Foundation
import CatalogCore

/// Preferences that aren't secret (the API key lives in `APIKeyStore`).
@MainActor @Observable
final class AppSettings {
    let defaults: UserDefaults

    var theme: ThemeChoice {
        didSet { defaults.set(theme.storageValue, forKey: "theme") }
    }
    /// The Claude model new chats use.
    var model: String {
        didSet { defaults.set(model, forKey: "model") }
    }
    var fileSort: FileSort {
        didSet { defaults.set(fileSort.rawValue, forKey: "fileSort") }
    }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        theme = ThemeChoice(storageValue: defaults.string(forKey: "theme"))
        model = ClaudeModel.named(defaults.string(forKey: "model")).id
        fileSort = defaults.string(forKey: "fileSort").flatMap(FileSort.init(rawValue:)) ?? .name
    }
}
