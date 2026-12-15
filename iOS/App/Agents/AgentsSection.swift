import SwiftUI
import CatalogCore

/// The Agents section: every chat, newest first, like Messages. Each row
/// shows who it's with, the last message, when, an unread dot and a
/// spinner while an agent is working.
struct AgentsSection: View {
    @Binding var path: [AgentsRoute]
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var choosingAgent = false

    var body: some View {
        NavigationStack(path: $path) {
            List {
                ForEach(model.chats.sorted) { session in
                    NavigationLink(value: AgentsRoute.chat(session.id)) {
                        ChatRow(session: session, agent: model.chats.agent(session.agentID))
                    }
                    .listRowBackground(Color.clear)
                    .listRowSeparatorTint(theme.hairline)
                    .accessibilityIdentifier("chat.row")
                    .swipeActions {
                        Button(role: .destructive) { model.chats.delete(session) } label: { Label("Delete", systemImage: "trash") }
                    }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // Room for the section indicator over the last rows.
            .contentMargins(.bottom, 64, for: .scrollContent)
            .overlay {
                if model.chats.sessions.isEmpty {
                    ContentUnavailableView {
                        Label("No Chats Yet", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Start a chat with an agent from your folder, or with Claude.")
                    } actions: {
                        Button("New Chat") { choosingAgent = true }.buttonStyle(.glassProminent)
                    }
                }
            }
            .refreshable { await model.chats.reloadAgents(in: model.folder.root) }
            .navigationTitle("Agents")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Button { choosingAgent = true } label: { Image(systemName: "square.and.pencil") }
                        .accessibilityLabel("New Chat")
                        .accessibilityIdentifier("chats.new")
                    SettingsButton()
                }
            }
            .containerBackground(.clear, for: .navigation)
            .navigationDestination(for: AgentsRoute.self) { route in
                Group {
                    switch route {
                    case .chat(let id):
                        if let session = model.chats.session(id) {
                            ChatView(session: session)
                        } else {
                            ContentUnavailableView("Chat Not Found", systemImage: "bubble.left")
                        }
                    }
                }
                .containerBackground(.clear, for: .navigation)
            }
            .sheet(isPresented: $choosingAgent) {
                NewChatSheet { agent in
                    let session = model.chats.newChat(agent: agent, model: model.settings.model)
                    path = [.chat(session.id)]
                }
                .environment(\.theme, theme)
                .presentationDetents([.medium, .large])
            }
            .task { await model.chats.reloadAgents(in: model.folder.root) }
        }
    }
}

struct ChatRow: View {
    let session: ChatSession
    let agent: AgentProfile?
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 12) {
            ZStack(alignment: .topLeading) {
                AgentAvatar(agent: agent, size: 46)
                if session.isUnread {
                    Circle().fill(theme.accent).frame(width: 10, height: 10).offset(x: -12, y: 18)
                        .accessibilityLabel("Unread")
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(session.title(agentName: agent?.name))
                        .font(theme.interface(.body, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if session.isResponding {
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
        let who = agent?.name ?? "Claude"
        return preview.isEmpty ? who : preview
    }
}

/// An agent's picture, or a monogram on a color derived from its name;
/// the generic assistant is a sparkle.
struct AgentAvatar: View {
    let agent: AgentProfile?
    var size: CGFloat = 32
    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else if let agent {
                Circle().fill(Self.color(for: agent.name).gradient)
                Text(String(agent.name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.42, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white)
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

    static func color(for name: String) -> Color {
        let hash = name.unicodeScalars.reduce(UInt32(5381)) { ($0 << 5) &+ $0 &+ $1.value }
        return Color(hue: Double(hash % 360) / 360, saturation: 0.5, brightness: 0.75)
    }
}

/// Choose who to talk to: the folder's agents, or Claude without a role.
struct NewChatSheet: View {
    let onChoose: (AgentProfile?) -> Void
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    choice(nil, title: "Claude", subtitle: "A general assistant for this folder")
                }
                Section {
                    if model.chats.agents.isEmpty {
                        Text(model.folder.root == nil ? "Choose a folder in Files to use its agents."
                             : "This folder has no agents yet. Agents made in Catalog on the Mac (agent-memories/) appear here.")
                            .font(theme.interface(.footnote))
                            .foregroundStyle(theme.secondary)
                    }
                    ForEach(model.chats.agents) { agent in
                        choice(agent, title: agent.name, subtitle: agent.tagline)
                    }
                } header: {
                    Text("Agents in \(model.folder.root?.lastPathComponent ?? "your folder")")
                }
            }
            .navigationTitle("New Chat")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
    }

    private func choice(_ agent: AgentProfile?, title: String, subtitle: String) -> some View {
        Button {
            dismiss()
            onChoose(agent)
        } label: {
            HStack(spacing: 12) {
                AgentAvatar(agent: agent, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(theme.interface(.body, weight: .medium)).foregroundStyle(theme.foreground)
                    Text(subtitle).font(theme.interface(.caption)).foregroundStyle(theme.secondary).lineLimit(2)
                }
            }
        }
        .accessibilityIdentifier("newChat.\(title)")
    }
}
