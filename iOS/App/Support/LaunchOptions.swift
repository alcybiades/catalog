import Foundation
import CatalogCore

/// Launch arguments for tests, screenshots and the simulator (see docs/ios.md).
/// None of them is honored without `-test-mode`, which also isolates
/// settings, chats and the folder from a normal session.
///
///     -test-mode              isolated defaults, chats in a temporary folder, no keychain
///     -fixtures               generate a sample folder (notes, tables, an image, an agent) and sample chats, and open it
///     -stub-agent             answer chats with a scripted agent (no network) that runs a real list_directory
///     -theme <name>           plasma, dark, dark-glass, light, light-glass, paper, system, system-glass (or automatic)
///     -section agents|files   the section to show first
///     -open <relative path>   push this file or folder in Files
///     -chat first|<n>         push the first (pinned first, then newest) or the nth chat in Agents
///     -settings               show the settings sheet
///     -draft <text>           type this into the pushed chat's composer
///     -send <text>            send this in the pushed chat once it shows (repeatable: each waits for quiet)
///     -attach <relative path> attach this folder file to the pushed chat's draft
///     -agents                 push the folder's agents list
///     -agent <name>|new       push an agent's editor (or New Agent)
///     -stage <scene>          (with -fixtures) a staged quiet-chat scene (QuietStage); -stage-details <agent> opens
///                             its details, -stage-large at the large detent, -stage-stop <s> presses Stop after s seconds
///     -focus-composer         raise the keyboard in the pushed chat
struct LaunchOptions {
    var testMode = false
    var fixtures = false
    var stubAgent = false
    var theme: String?
    var section: AppSection?
    var open: String?
    var openChat = false
    /// Which chat `-chat` pushes (0: the first).
    var chatIndex = 0
    var settings = false
    var draft: String?
    var sends: [String] = []
    var attach: String?
    var showAgents = false
    var agentEditor: String?
    var stage: String?
    var stageDetails: String?
    var stageLarge = false
    var stageStop: Double?
    var focusComposer = false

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
        if let chat = value("-chat") {
            openChat = true
            chatIndex = Int(chat).map { max(0, $0 - 1) } ?? 0
        }
        settings = arguments.contains("-settings")
        draft = value("-draft")
        sends = arguments.indices.filter { arguments[$0] == "-send" && $0 + 1 < arguments.count }.map { arguments[$0 + 1] }
        attach = value("-attach")
        showAgents = arguments.contains("-agents")
        agentEditor = value("-agent")
        stage = value("-stage")
        stageDetails = value("-stage-details")
        stageLarge = arguments.contains("-stage-large")
        stageStop = value("-stage-stop").flatMap(Double.init)
        focusComposer = arguments.contains("-focus-composer")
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
