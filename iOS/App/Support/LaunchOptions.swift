import Foundation
import CatalogCore

/// Launch arguments for tests, screenshots and the simulator (see docs/ios.md).
/// None of them is honored without `-test-mode`, which also isolates
/// settings, chats and the folder from a normal session.
///
///     -test-mode              isolated defaults, chats in a temporary folder, no keychain
///     -fixtures               generate a sample folder (notes, tables, an image, an agent) and sample chats, and open it
///     -stub-agent             answer chats with a scripted agent (no network) that runs a real list_directory
///     -theme <name>           plasma, dark, dark-glass, light, light-glass, paper, automatic
///     -section agents|files   the section to show first
///     -open <relative path>   push this file or folder in Files
///     -chat first             push the first chat in Agents
///     -settings               show the settings sheet
struct LaunchOptions {
    var testMode = false
    var fixtures = false
    var stubAgent = false
    var theme: String?
    var section: AppSection?
    var open: String?
    var openChat = false
    var settings = false

    static let current = LaunchOptions(arguments: ProcessInfo.processInfo.arguments)

    init(arguments: [String]) {
        testMode = arguments.contains("-test-mode")
        guard testMode else { return }
        func value(_ flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else { return nil }
            return arguments[index + 1]
        }
        fixtures = arguments.contains("-fixtures")
        stubAgent = arguments.contains("-stub-agent")
        theme = value("-theme")
        section = value("-section").flatMap(AppSection.init(rawValue:))
        open = value("-open")
        openChat = value("-chat") == "first"
        settings = arguments.contains("-settings")
    }

    /// A per-launch temporary folder for test-mode state.
    static let testRoot: URL = {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CatalogTests-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()
}

enum AppSection: String, CaseIterable, Codable, Identifiable {
    case agents, files
    var id: String { rawValue }
    var title: String { self == .agents ? "Agents" : "Files" }
    var symbol: String { self == .agents ? "bubble.left.and.bubble.right" : "folder" }
}
