import Foundation
import CatalogCore

/// The app's state: settings, the picked folder, chats and the agent
/// transport. One per process; views read it from the environment.
@MainActor @Observable
final class AppModel {
    let options: LaunchOptions
    let settings: AppSettings
    let folder: FolderStore
    let chats: ChatStore
    let apiKey: APIKeyStore
    let background: BackgroundTurns
    var showSettings = false
    /// A file to show in the Files section (cross-section navigation from a chat).
    var filesRequest: String?
    /// A chat to show (a tapped notification).
    var chatRequest: UUID?
    @ObservationIgnored private var notificationRouter: NotificationRouter?

    init(options: LaunchOptions = .current) {
        self.options = options
        let defaults: UserDefaults
        let chatDirectory: URL
        if options.testMode {
            let suite = "CatalogTests-\(UUID().uuidString)"
            defaults = UserDefaults(suiteName: suite) ?? .standard
            chatDirectory = LaunchOptions.testRoot.appendingPathComponent("Chats", isDirectory: true)
        } else {
            defaults = .standard
            chatDirectory = ChatStore.standardDirectory()
        }
        settings = AppSettings(defaults: defaults)
        folder = FolderStore(defaults: defaults)
        chats = ChatStore(archive: ChatArchive(directory: chatDirectory))
        apiKey = APIKeyStore(inMemory: options.testMode)
        background = BackgroundTurns(notificationsEnabled: !options.testMode)
        if let theme = options.theme { settings.theme = ThemeChoice(storageValue: theme) }
        showSettings = options.settings
        chats.contextProvider = { [unowned self] in self.turnContext() }
        background.attach(chats)
        if background.notificationsEnabled {
            notificationRouter = NotificationRouter { [weak self] chat in self?.chatRequest = chat }
        }
    }

    /// Restores the folder and chats (or stages fixtures in test mode).
    func start() {
        if options.fixtures {
            let root = Fixtures.makeFolder(in: LaunchOptions.testRoot)
            folder.useWithoutBookmark(root)
            var staged = Fixtures.chats(workspace: root)
            if let scene = options.stage {
                QuietStage.addCartographer(to: root)
                staged.append(QuietStage.chat(scene, workspace: root))
            }
            chats.stage(staged)
        } else if !options.testMode {
            folder.restore()
            chats.load()
        }
        Task { await chats.reloadAgents(in: folder.root) }
    }

    /// Where agents' file tools act: the picked folder, else a private
    /// scratch folder so a chat still works before one is picked.
    var agentScope: FileScope {
        if let scope = folder.scope { return scope }
        let scratch = (options.testMode ? LaunchOptions.testRoot
                       : FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0])
            .appendingPathComponent("Scratch", isDirectory: true)
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return FileScope(root: scratch)
    }

    /// The agent backend: the Messages API with the user's key, or the
    /// scripted stand-in in test mode.
    var transport: AgentTransport {
        if let scene = options.stage { return QuietStage.transport(scene) }
        if options.stubAgent { return ScriptedTransport.demoRouter }
        return ClaudeAPITransport(apiKey: apiKey.provider)
    }

    func turnContext() -> ChatTurnContext {
        ChatTurnContext(transport: transport, scope: agentScope, roster: chats.agents, permissions: chats.permissions)
    }

    func turnContext(for session: ChatSession) -> ChatTurnContext { turnContext() }

    /// Shows `path` (relative to the folder) in the Files section.
    func showInFiles(_ path: String) {
        filesRequest = path
    }

    func folderChanged() {
        Task { await chats.reloadAgents(in: folder.root) }
    }
}
