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
}

/// The app's two full-screen sections, Agents and Files, side by side:
/// swipe between them (at the root of a section) or tap the glass
/// indicator. The section, and how deep each section is navigated, are
/// restored with the scene.
struct RootView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var systemScheme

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
            if let open = options.open {
                let parts = open.split(separator: "/").map(String.init)
                var routes: [FilesRoute] = []
                for index in parts.indices.dropLast() { routes.append(.folder(parts[...index].joined(separator: "/"))) }
                if let root = model.folder.root {
                    let url = root.appendingPathComponent(open)
                    let isFolder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
                    routes.append(isFolder ? .folder(open) : .file(open))
                }
                filesPath = routes
            }
            if options.openChat, let first = model.chats.sorted.first { agentsPath = [.chat(first.id)] }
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
                if case .chat(let id) = route { return model.chats.session(id) != nil }
                return false
            })
        }
    }
}
