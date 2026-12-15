import SwiftUI
import CatalogCore

/// The Agents section: every chat, pinned first then newest, like Messages.
/// Each row shows who it's with (a group overlaps two avatars), the last
/// message, when, an unread dot, a spinner while an agent works and a
/// raised hand while one waits for approval. Search, pin, rename and
/// delete from swipes or the context menu; group by agent from the menu.
struct AgentsSection: View {
    @Binding var path: [AgentsRoute]
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var choosingAgent = false
    @State private var query = ""
    @State private var renaming: ChatSession?
    @State private var newTitle = ""
    @AppStorage("chatGrouping") private var grouping = Grouping.recent.rawValue

    enum Grouping: String, CaseIterable, Identifiable {
        case recent, agent
        var id: String { rawValue }
        var title: String { self == .recent ? "Recent" : "By Agent" }
    }

    private var roster: [AgentProfile] { model.chats.agents }

    private var filtered: [ChatSession] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.chats.sorted }
        return model.chats.sorted.filter { session in
            session.title(roster: roster).localizedCaseInsensitiveContains(query)
                || session.participants.contains { session.name(of: $0, in: roster).localizedCaseInsensitiveContains(query) }
                || session.items.contains { ($0.kind == .user || $0.kind == .assistant) && $0.text.localizedCaseInsensitiveContains(query) }
        }
    }

    /// Sections: one list, or one per agent (group chats under "Groups").
    private var sections: [(title: String?, chats: [ChatSession])] {
        let chats = filtered
        guard Grouping(rawValue: grouping) == .agent else { return [(nil, chats)] }
        var byKey: [String: [ChatSession]] = [:]
        for chat in chats {
            let key = chat.participants.count > 1 ? "Groups"
                : chat.participants.first.map { chat.name(of: $0, in: roster) } ?? "Claude"
            byKey[key, default: []].append(chat)
        }
        return byKey.keys.sorted { a, b in
            a == "Groups" ? false : b == "Groups" ? true : a.localizedStandardCompare(b) == .orderedAscending
        }.map { ($0, byKey[$0]!) }
    }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !model.apiKey.isConfigured && !model.options.stubAgent {
                    NoKeyBanner().listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
                ForEach(sections, id: \.title) { section in
                    Section {
                        ForEach(section.chats) { session in row(session) }
                    } header: {
                        if let title = section.title { Text(title).font(theme.interface(.footnote, weight: .semibold)) }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // Room for the section indicator over the last rows.
            .contentMargins(.bottom, 64, for: .scrollContent)
            .searchable(text: $query, prompt: "Search chats")
            .overlay { emptyState }
            .refreshable { await model.chats.reloadAgents(in: model.folder.root) }
            .navigationTitle("Agents")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("Group", selection: $grouping) {
                            ForEach(Grouping.allCases) { Text($0.title).tag($0.rawValue) }
                        }
                        Button { path.append(.agents) } label: { Label("Agents in This Folder", systemImage: "person.2") }
                            .accessibilityIdentifier("chats.agents")
                    } label: {
                        Image(systemName: "ellipsis")
                    }
                    .accessibilityLabel("More")
                    .accessibilityIdentifier("chats.more")
                    Button { choosingAgent = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New Chat")
                        .accessibilityIdentifier("chats.new")
                    SettingsButton()
                }
            }
            .containerBackground(.clear, for: .navigation)
            .navigationDestination(for: AgentsRoute.self) { route in
                destination(route).containerBackground(.clear, for: .navigation)
            }
            .sheet(isPresented: $choosingAgent) {
                NewChatSheet { agents in
                    let session = model.chats.newChat(agents: agents, workspace: model.folder.root, model: model.settings.model)
                    path = [.chat(session.id)]
                } onNewAgent: {
                    path = [.agents, .newAgent]
                }
                .environment(\.theme, theme)
                .presentationDetents([.medium, .large])
            }
            .alert("Rename Chat", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
                TextField("Name", text: $newTitle)
                Button("Rename") {
                    let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
                    renaming?.customTitle = title.isEmpty ? nil : title
                    renaming = nil
                }
                Button("Cancel", role: .cancel) { renaming = nil }
            } message: {
                Text("Leave it empty to name the chat by its first message.")
            }
            .task { await model.chats.reloadAgents(in: model.folder.root) }
        }
    }

    private func row(_ session: ChatSession) -> some View {
        NavigationLink(value: AgentsRoute.chat(session.id)) {
            ChatRow(session: session, roster: roster)
        }
        .listRowBackground(Color.clear)
        .listRowSeparatorTint(theme.hairline)
        .accessibilityIdentifier("chat.row")
        .swipeActions(edge: .trailing) {
            Button(role: .destructive) { model.chats.delete(session) } label: { Label("Delete", systemImage: "trash") }
            Button { startRename(session) } label: { Label("Rename", systemImage: "pencil") }.tint(.indigo)
        }
        .swipeActions(edge: .leading) {
            Button { session.pinned.toggle() } label: {
                Label(session.pinned ? "Unpin" : "Pin", systemImage: session.pinned ? "pin.slash" : "pin")
            }
            .tint(.orange)
            if session.isUnread {
                Button { model.chats.markRead(session) } label: { Label("Read", systemImage: "envelope.open") }.tint(.blue)
            }
        }
        .contextMenu {
            Button { session.pinned.toggle() } label: { Label(session.pinned ? "Unpin" : "Pin", systemImage: session.pinned ? "pin.slash" : "pin") }
            Button { startRename(session) } label: { Label("Rename…", systemImage: "pencil") }
            Button(role: .destructive) { model.chats.delete(session) } label: { Label("Delete", systemImage: "trash") }
        }
    }

    private func startRename(_ session: ChatSession) {
        newTitle = session.customTitle ?? session.title(roster: roster)
        renaming = session
    }

    @ViewBuilder
    private var emptyState: some View {
        if model.chats.sessions.isEmpty {
            ContentUnavailableView {
                Label("No Chats Yet", systemImage: "bubble.left.and.bubble.right")
            } description: {
                Text(model.folder.root == nil ? "Start a chat with Claude, or choose a folder in Files to work with its agents."
                     : "Start a chat with an agent from your folder, or with Claude.")
            } actions: {
                Button("New Chat") { choosingAgent = true }.buttonStyle(.glassProminent)
            }
        } else if filtered.isEmpty {
            ContentUnavailableView.search(text: query)
        }
    }

    @ViewBuilder
    private func destination(_ route: AgentsRoute) -> some View {
        switch route {
        case .chat(let id):
            if let session = model.chats.session(id) {
                ChatView(session: session)
            } else {
                ContentUnavailableView("Chat Not Found", systemImage: "bubble.left")
            }
        case .agents:
            AgentListView(path: $path)
        case .agent(let id):
            if let agent = model.chats.agent(id) {
                AgentEditor(agent: agent) { path.removeLast() }
            } else {
                ContentUnavailableView("Agent Not Found", systemImage: "person.crop.circle.badge.questionmark")
            }
        case .newAgent:
            AgentEditor(agent: nil) { path.removeLast() }
        }
    }
}

/// "Add your API key" at the top of the list while there's none.
struct NoKeyBanner: View {
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "key.horizontal").font(.title3).foregroundStyle(theme.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text("Add your Claude API key").font(theme.interface(.subheadline, weight: .semibold))
                Text("Agents answer through the Claude API with your key.").font(theme.interface(.caption)).foregroundStyle(theme.secondary)
            }
            Spacer(minLength: 0)
            Button("Add") { model.showSettings = true }.buttonStyle(.glass)
        }
        .padding(12)
        .background(theme.fill, in: RoundedRectangle(cornerRadius: 16))
        .accessibilityIdentifier("chats.noKey")
    }
}

struct ChatRow: View {
    let session: ChatSession
    let roster: [AgentProfile]
    @Environment(\.theme) private var theme

    private var agents: [AgentProfile] { session.participants.compactMap { id in roster.first { $0.id == id } } }

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .topLeading) {
                AgentAvatarStack(agents: agents, isGroup: session.participants.count > 1, size: 46)
                if session.isUnread {
                    Circle().fill(theme.accent).frame(width: 10, height: 10).offset(x: -12, y: 18)
                        .accessibilityLabel("Unread")
                        .accessibilityIdentifier("chat.unread")
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    if session.pinned {
                        Image(systemName: "pin.fill").font(.caption2).foregroundStyle(theme.secondary).accessibilityLabel("Pinned")
                    }
                    Text(session.title(roster: roster))
                        .font(theme.interface(.body, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if session.awaitingApproval {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityLabel("Waiting for your approval")
                    } else if session.isResponding {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(ChatSummary.relativeTime(session.lastActivity))
                            .font(theme.interface(.footnote))
                            .foregroundStyle(theme.secondary)
                    }
                }
                Text(subtitle)
                    .font(theme.interface(.subheadline))
                    .foregroundStyle(theme.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 4)
    }

    private var subtitle: String {
        let preview = session.preview
        let who = session.participants.isEmpty ? "Claude" : ChatLog.list(session.participants.map { session.name(of: $0, in: roster) })
        return preview.isEmpty ? who : preview
    }
}

/// An agent's picture, or a monogram on a color derived from its name (the
/// Mac's palette and initials); the generic assistant is a sparkle.
struct AgentAvatar: View {
    let agent: AgentProfile?
    var size: CGFloat = 32
    @State private var image: UIImage?

    static let palette: [UInt32] = [0x5B7FD6, 0x3E9C8F, 0xC7653E, 0x8D62C9, 0xC24E6E, 0x4F8F4A,
                                    0xB0832B, 0x2F86B3, 0x9B5A3C, 0x6A6FC2, 0x3C8C6E, 0xA4508F]

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let agent {
                let hex = Self.colorHex(for: agent.name)
                let initials = Self.initials(of: agent.name)
                Circle().fill(LinearGradient(colors: [Self.color(hex).mix(with: .white, by: 0.12), Self.color(hex)], startPoint: .top, endPoint: .bottom))
                Text(initials)
                    .font(.system(size: size * (initials.count > 1 ? 0.38 : 0.44), weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
                    .minimumScaleFactor(0.5)
            } else {
                Circle().fill(LinearGradient(colors: [Color(red: 0.85, green: 0.47, blue: 0.34), Color(red: 0.62, green: 0.32, blue: 0.62)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                Image(systemName: "sparkle").font(.system(size: size * 0.45, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
        .task(id: agent?.avatarURL) {
            guard let url = agent?.avatarURL else { image = nil; return }
            image = await Task.detached { ImageLoading.downsampled(url, maxPixels: 256) }.value
        }
    }

    /// A stable FNV-1a hash, as the Mac's `AgentMonogram`.
    static func colorHex(for name: String) -> UInt32 {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in name.lowercased().utf8 { hash = (hash ^ UInt64(byte)) &* 0x100000001b3 }
        return palette[Int(hash % UInt64(palette.count))]
    }

    static func initials(of name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).filter { !$0.isEmpty }
        return words.prefix(2).compactMap(\.first).map { String($0).uppercased() }.joined()
    }

    static func color(_ hex: UInt32) -> Color {
        Color(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// One avatar, or two overlapping diagonally for a group (as on the Mac's chat list).
struct AgentAvatarStack: View {
    let agents: [AgentProfile]
    var isGroup = false
    var size: CGFloat = 46
    @Environment(\.theme) private var theme

    var body: some View {
        if isGroup, agents.count >= 2 {
            let small = size * 0.68
            ZStack(alignment: .topLeading) {
                AgentAvatar(agent: agents[0], size: small)
                AgentAvatar(agent: agents[1], size: small)
                    .overlay(Circle().stroke(theme.background, lineWidth: 2))
                    .offset(x: size - small, y: size - small)
            }
            .frame(width: size, height: size, alignment: .topLeading)
        } else {
            AgentAvatar(agent: agents.first, size: size)
        }
    }
}

/// Who to talk to: Claude alone, one agent, or several (a group chat).
struct NewChatSheet: View {
    let onChoose: ([AgentProfile]) -> Void
    var onNewAgent: (() -> Void)?
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss
    @State private var selected: [UUID] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        dismiss()
                        onChoose([])
                    } label: {
                        row(nil, title: "Claude", subtitle: "A general assistant for this folder", checked: false)
                    }
                    .accessibilityIdentifier("newChat.Claude")
                }
                Section {
                    if model.chats.agents.isEmpty {
                        Text(model.folder.root == nil ? "Choose a folder in Files to use its agents."
                             : "This folder has no agents yet. Make one here, or in Catalog on the Mac.")
                            .font(theme.interface(.footnote))
                            .foregroundStyle(theme.secondary)
                    }
                    ForEach(model.chats.agents) { agent in
                        Button {
                            if selected.isEmpty {
                                dismiss()
                                onChoose([agent])
                            } else {
                                toggle(agent)
                            }
                        } label: {
                            row(agent, title: agent.name, subtitle: agent.tagline, checked: selected.contains(agent.id))
                        }
                        .accessibilityIdentifier("newChat.\(agent.name)")
                        .swipeActions(edge: .leading) {
                            Button { toggle(agent) } label: { Label("Add to Group", systemImage: "person.2.badge.plus") }.tint(.indigo)
                        }
                        .contextMenu {
                            Button { toggle(agent) } label: { Label("Add to Group", systemImage: "person.2.badge.plus") }
                        }
                    }
                    if model.folder.root != nil, let onNewAgent {
                        Button {
                            dismiss()
                            onNewAgent()
                        } label: {
                            Label("New Agent…", systemImage: "plus.circle")
                        }
                        .accessibilityIdentifier("newChat.newAgent")
                    }
                } header: {
                    Text("Agents in \(model.folder.root?.lastPathComponent ?? "your folder")")
                } footer: {
                    if model.chats.agents.count > 1 {
                        Text("Tap an agent to talk to it, or choose Group and pick several: they can hand work to each other with @mentions.")
                    }
                }
            }
            .navigationTitle("New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                if model.chats.agents.count > 1 {
                    ToolbarItem(placement: .confirmationAction) {
                        if selected.isEmpty {
                            Button("Group") { selected = model.chats.agents.prefix(2).map(\.id) }
                                .accessibilityIdentifier("newChat.group")
                        } else {
                            Button("Start") {
                                let agents = selected.compactMap { id in model.chats.agents.first { $0.id == id } }
                                dismiss()
                                onChoose(agents)
                            }
                            .disabled(selected.count < 1)
                            .accessibilityIdentifier("newChat.start")
                        }
                    }
                }
            }
        }
    }

    private func toggle(_ agent: AgentProfile) {
        if let index = selected.firstIndex(of: agent.id) { selected.remove(at: index) } else { selected.append(agent.id) }
    }

    private func row(_ agent: AgentProfile?, title: String, subtitle: String, checked: Bool) -> some View {
        HStack(spacing: 12) {
            AgentAvatar(agent: agent, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(theme.interface(.body, weight: .medium)).foregroundStyle(theme.foreground)
                Text(subtitle).font(theme.interface(.caption)).foregroundStyle(theme.secondary).lineLimit(2)
            }
            Spacer(minLength: 0)
            if !selected.isEmpty, agent != nil {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle").foregroundStyle(checked ? theme.accent : theme.dim)
            }
        }
    }
}
