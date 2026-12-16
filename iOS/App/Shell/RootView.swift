import SwiftUI
import CatalogCore

/// A screen inside the Files section, by path relative to the folder (so
/// it restores across launches as long as the file is still there).
enum FilesRoute: Hashable, Codable {
    case folder(String)
    case file(String)
}

/// A screen inside the Agents section.
enum AgentsRoute: Hashable, Codable {
    case chat(UUID)
    /// The folder's agents.
    case agents
    /// An agent's profile editor.
    case agent(UUID)
    case newAgent
}

/// The app's two full-screen sections, Agents and Files, side by side:
/// swipe between them (at the root of a section) or tap the glass
/// indicator. The section, and how deep each section is navigated, are
/// restored with the scene.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.scenePhase) private var scenePhase

    @SceneStorage("section") private var storedSection = AppSection.agents.rawValue
    @SceneStorage("filesPath") private var storedFilesPath = Data()
    @SceneStorage("agentsPath") private var storedAgentsPath = Data()

    @State private var section: AppSection = .agents
    @State private var filesPath: [FilesRoute] = []
    @State private var agentsPath: [AgentsRoute] = []
    @State private var restored = false

    private var theme: AppTheme { AppTheme(kind: model.settings.theme.resolved(for: systemScheme)) }

    var body: some View {
        @Bindable var model = model
        SectionPager(section: $section, pagingEnabled: currentPathIsEmpty) {
            AgentsSection(path: $agentsPath)
        } files: {
            FilesSection(path: $filesPath)
        }
        .overlay(alignment: .bottom) {
            if currentPathIsEmpty {
                SectionIndicator(section: $section)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.smooth(duration: 0.25), value: currentPathIsEmpty)
        .background { ThemedBackground() }
        .environment(\.theme, theme)
        .environment(\.composerMicControl, DictationCenter.shared(for: model).micControl)
        .font(theme.interface())
        .foregroundStyle(theme.foreground)
        .tint(theme.accent)
        .preferredColorScheme(model.settings.theme == .automatic ? nil : theme.colorScheme)
        .sheet(isPresented: $model.showSettings) {
            SettingsSheet()
                .environment(\.theme, theme)
                .preferredColorScheme(model.settings.theme == .automatic ? nil : theme.colorScheme)
        }
        .onAppear(perform: restore)
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background: model.background.enteredBackground()
            case .active:
                model.background.enteredForeground()
                Task { await model.chats.reloadAgents(in: model.folder.root) }
            default: break
            }
        }
        // A chat asked to show a file: switch to Files and push it.
        .onChange(of: model.filesRequest) { _, request in
            guard let request else { return }
            model.filesRequest = nil
            filesPath = routes(for: request)
            section = .files
        }
        // A notification was tapped: show its chat.
        .onChange(of: model.chatRequest) { _, request in
            guard let request, model.chats.session(request) != nil else { return }
            model.chatRequest = nil
            section = .agents
            agentsPath = [.chat(request)]
        }
        .onChange(of: section) { storedSection = section.rawValue }
        .onChange(of: filesPath) { storedFilesPath = (try? JSONEncoder().encode(filesPath)) ?? Data() }
        .onChange(of: agentsPath) { storedAgentsPath = (try? JSONEncoder().encode(agentsPath)) ?? Data() }
    }

    private var currentPathIsEmpty: Bool {
        section == .agents ? agentsPath.isEmpty : filesPath.isEmpty
    }

    private func restore() {
        guard !restored else { return }
        restored = true
        let options = model.options
        if options.testMode {
            // Tests start from their arguments, not from a previous run.
            section = options.section ?? .agents
            if let open = options.open { filesPath = routes(for: open) }
            let chats = model.chats.sorted
            if options.openChat, options.chatIndex < chats.count { agentsPath = [.chat(chats[options.chatIndex].id)] }
            if options.stage != nil { agentsPath = [.chat(QuietStage.chatID)] }
            if options.showAgents { agentsPath = [.agents] }
            if let editor = options.agentEditor {
                if editor == "new" {
                    agentsPath = [.agents, .newAgent]
                } else {
                    // Agents load in the background: push once they're in.
                    Task {
                        for _ in 0..<50 where model.chats.agents.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                        if let agent = AgentProfiles.agent(named: editor, in: model.chats.agents) { agentsPath = [.agents, .agent(agent.id)] }
                    }
                }
            }
            return
        }
        section = AppSection(rawValue: storedSection) ?? .agents
        if let files = try? JSONDecoder().decode([FilesRoute].self, from: storedFilesPath), let root = model.folder.root {
            // Only screens whose files still exist.
            filesPath = Array(files.prefix { route in
                switch route {
                case .folder(let path), .file(let path):
                    CoordinatedFiles.exists(root.appendingPathComponent(path))
                }
            })
        }
        if let chats = try? JSONDecoder().decode([AgentsRoute].self, from: storedAgentsPath) {
            agentsPath = Array(chats.prefix { route in
                switch route {
                case .chat(let id): model.chats.session(id) != nil
                case .agents: true
                case .agent, .newAgent: false
                }
            })
        }
    }

    /// The Files screens leading to `path` (its folders, then it).
    private func routes(for path: String) -> [FilesRoute] {
        let parts = path.split(separator: "/").map(String.init)
        var routes: [FilesRoute] = []
        for index in parts.indices.dropLast() { routes.append(.folder(parts[...index].joined(separator: "/"))) }
        if let root = model.folder.root {
            let url = root.appendingPathComponent(path)
            let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            routes.append(isFolder ? .folder(path) : .file(path))
        }
        return routes
    }
}
