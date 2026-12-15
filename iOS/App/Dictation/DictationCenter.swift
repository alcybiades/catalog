import SwiftUI
import CatalogCore

/// The app's dictation: settings, services and one controller per text
/// target. Injected into the composer's mic slot at the root:
/// `.environment(\.composerMicControl, DictationCenter.shared(for: model).micControl)`.
@MainActor
final class DictationCenter {
    let settings: DictationSettings
    let services: DictationServices
    let demo: DictationDemo
    private let controllers = NSMapTable<AnyObject, DictationController>.weakToStrongObjects()

    private static var instance: DictationCenter?
    /// Test-mode dictation flags.
    static let demo = DictationDemo(arguments: ProcessInfo.processInfo.arguments)

    static func shared(for model: AppModel) -> DictationCenter {
        if let instance { return instance }
        let center = DictationCenter(model: model)
        instance = center
        return center
    }

    private init(model: AppModel) {
        settings = DictationSettings(defaults: model.settings.defaults)
        demo = Self.demo
        var services = DictationServices.live
        services.folderTerms = { [weak model] in
            guard let model else { return ([], []) }
            let agents = model.chats.agents.map(\.name)
            let root = model.folder.root
            let files = await Task.detached(priority: .utility) { root.map { DictationCenter.names(in: $0) } ?? [] }.value
            return (agents, files)
        }
        services.apiKey = { [weak model] in
            guard let model, model.apiKey.isConfigured else { return nil }
            return model.apiKey.provider
        }
        demo.configure(&services, settings: settings)
        self.services = services
    }

    func controller(for target: AnyObject) -> DictationController {
        if let existing = controllers.object(forKey: target) { return existing }
        let controller = DictationController(settings: settings, services: services)
        controllers.setObject(controller, forKey: target)
        return controller
    }

    /// The composer's mic button and the live strip above its field.
    var micControl: ComposerMicControl {
        ComposerMicControl(make: { input in
            AnyView(MicButton(target: input, controller: self.controller(for: input), demo: self.demo))
        }, accessory: { input in
            AnyView(DictationStrip(target: input, controller: self.controller(for: input)))
        })
    }

    /// File and folder names two levels deep (at most 600), for the vocabulary.
    nonisolated static func names(in root: URL) -> [String] {
        guard let enumerator = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var names: [String] = []
        for case let url as URL in enumerator {
            if enumerator.level > 2 { enumerator.skipDescendants(); continue }
            var name = url.lastPathComponent
            // iCloud placeholders: ".Name.icloud".
            if name.hasPrefix("."), name.hasSuffix(".icloud") { name = String(name.dropFirst().dropLast(7)) }
            names.append(name)
            if names.count >= 600 { break }
        }
        return names
    }
}

extension ComposerInput: DictationTarget {
    var dictationText: String { draft }

    var dictationSelection: Range<Int>? {
        guard let selection, case .selection(let range) = selection.indices,
              range.upperBound <= draft.endIndex else { return nil }
        let lower = draft.distance(from: draft.startIndex, to: range.lowerBound)
        let upper = draft.distance(from: draft.startIndex, to: range.upperBound)
        return lower..<max(lower, upper)
    }

    func setDictationText(_ text: String, cursor: Int) {
        draft = text
        let index = text.index(text.startIndex, offsetBy: min(max(cursor, 0), text.count))
        selection = TextSelection(insertionPoint: index)
    }

    func submitDictation() { submit() }
}
