import SwiftUI
import CatalogCore

/// One chat: the transcript (your messages right, the agent's left with
/// Markdown, tool activity inline), streaming as it arrives, and the
/// composer.
struct ChatView: View {
    let session: ChatSession
    @Environment(AppModel.self) private var model
    @Environment(\.theme) private var theme
    @State private var input = ComposerInput()
    @State private var openFile: String?

    private var agent: AgentProfile? { model.chats.agent(session.agentID) }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    ForEach(session.visibleItems) { item in
                        ChatItemView(item: item, agent: agent) { path in openFile = path }
                            .id(item.id)
                    }
                    if session.isResponding, session.items.last?.status != .running {
                        TypingIndicator(agent: agent).id("typing")
                    }
                    Color.clear.frame(height: 4).id("bottom")
                }
                .padding(.horizontal, 14)
                .padding(.top, 8)
            }
            .scrollDismissesKeyboard(.interactively)
            .defaultScrollAnchor(.bottom)
            .onChange(of: session.items.last?.text) { proxy.scrollTo("bottom", anchor: .bottom) }
            .onChange(of: session.items.count) {
                withAnimation(.smooth(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
        }
        .safeAreaInset(edge: .bottom) {
            Composer(input: input, placeholder: "Message \(agent?.name ?? "Claude")…", isResponding: session.isResponding,
                     onSend: send, onStop: session.stop)
        }
        .navigationTitle(agent?.name ?? "Claude")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 0) {
                    Text(agent?.name ?? "Claude").font(theme.interface(.headline, weight: .semibold))
                    Text(ClaudeModel.named(session.model).name).font(theme.interface(.caption2)).foregroundStyle(theme.secondary)
                }
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker("Model", selection: Binding(get: { session.model }, set: { session.model = $0 })) {
                        ForEach(ClaudeModel.all) { Text($0.name).tag($0.id) }
                    }
                } label: {
                    AgentAvatar(agent: agent, size: 30)
                }
                .accessibilityLabel("Model")
            }
        }
        .sheet(item: Binding(get: { openFile.map(IdentifiedPath.init) }, set: { openFile = $0?.path })) { item in
            NavigationStack {
                FileViewerHost(file: OpenedFile(url: model.agentScope.root.appendingPathComponent(item.path), scope: model.agentScope))
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Close") { openFile = nil } } }
            }
            .environment(\.theme, theme)
        }
        .onAppear {
            input.onSubmit = send
            model.chats.markRead(session)
        }
    }

    private func send() {
        let text = input.draft
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        input.draft = ""
        session.send(text, context: model.turnContext(for: session))
    }

    private struct IdentifiedPath: Identifiable {
        let path: String
        var id: String { path }
    }
}

struct ChatItemView: View {
    let item: ChatItem
    let agent: AgentProfile?
    let onOpen: (String) -> Void
    @Environment(\.theme) private var theme

    var body: some View {
        switch item.kind {
        case .user:
            HStack {
                Spacer(minLength: 48)
                Text(item.text)
                    .font(theme.body(.body))
                    .foregroundStyle(theme.bubbleText)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(theme.bubble, in: RoundedRectangle(cornerRadius: 18))
                    .textSelection(.enabled)
                    .accessibilityIdentifier("chat.user")
            }
        case .assistant:
            MarkdownBlocksView(blocks: MarkdownBlocks.parse(item.text), compact: true)
                .padding(.vertical, 2)
                .padding(.trailing, 24)
                .accessibilityIdentifier("chat.assistant")
        case .tool:
            Button { if let path = item.path { onOpen(path) } } label: {
                HStack(spacing: 8) {
                    Group {
                        switch item.status {
                        case .running: ProgressView().controlSize(.mini)
                        case .done: Image(systemName: "checkmark.circle")
                        case .failed: Image(systemName: "exclamationmark.circle").foregroundStyle(theme.danger)
                        }
                    }
                    .frame(width: 16)
                    Text(item.text).lineLimit(2)
                    if item.path != nil { Image(systemName: "chevron.right").font(.caption2) }
                }
                .font(theme.interface(.footnote))
                .foregroundStyle(theme.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(theme.fill, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(item.path == nil)
            .accessibilityIdentifier("chat.tool")
        case .error:
            Label(item.text, systemImage: "exclamationmark.triangle")
                .font(theme.interface(.footnote))
                .foregroundStyle(theme.danger)
                .padding(.vertical, 4)
                .accessibilityIdentifier("chat.error")
        }
    }
}

struct TypingIndicator: View {
    let agent: AgentProfile?
    @Environment(\.theme) private var theme

    var body: some View {
        HStack(spacing: 8) {
            AgentAvatar(agent: agent, size: 22)
            Image(systemName: "ellipsis")
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .foregroundStyle(theme.secondary)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(theme.fill, in: Capsule())
        }
        .accessibilityLabel("\(agent?.name ?? "Claude") is working")
    }
}
