import Foundation
import CatalogCore

/// One transcript entry as the chat screen shows it.
struct ChatItem: Identifiable, Equatable {
    enum Kind: String { case user, assistant, tool, error }
    enum Status: String { case running, done, failed }

    var id = UUID()
    var kind: Kind
    var text: String
    var status: Status = .done
    /// A file to open from a tool row, relative to the folder.
    var path: String?
    /// The agent that wrote it (nil: the user or the generic assistant).
    var author: UUID?

    var isPass: Bool { kind == .assistant && text.trimmingCharacters(in: .whitespacesAndNewlines) == AgentPrompts.pass }
}

/// Where a turn runs: the transport, the folder, and who is answering.
struct ChatTurnContext {
    var transport: AgentTransport
    var scope: FileScope
    /// The agent this chat talks to, if any, and everyone in the folder.
    var agent: AgentProfile?
    var roster: [AgentProfile]
}

/// One chat: its transcript, its Messages API history and its running turn.
/// v1 runs one participant per chat (an agent from the folder, or the
/// generic assistant). The agents engineer extends this to the Mac's
/// multi-agent routing (docs/multi-agent.md); the stored format already
/// has room for it (`participants`, per-agent `threads`).
@MainActor @Observable
final class ChatSession: Identifiable {
    let id: UUID
    var items: [ChatItem]
    var agentID: UUID?
    var model: String {
        didSet { if model != oldValue { onChange?(self) } }
    }
    var lastActivity: Date
    var isUnread: Bool
    private(set) var isResponding = false
    /// The Messages API conversation (the thread's history).
    private(set) var history: [JSONValue]
    @ObservationIgnored var workspace: URL?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Called when the chat should be saved (a turn ended, a message was sent).
    @ObservationIgnored var onChange: ((ChatSession) -> Void)?

    init(id: UUID = UUID(), agentID: UUID?, model: String) {
        self.id = id
        self.agentID = agentID
        self.model = model
        items = []
        history = []
        lastActivity = Date()
        isUnread = false
    }

    var visibleItems: [ChatItem] { items.filter { !$0.isPass } }

    /// The first thing the user said, else the agent's name.
    func title(agentName: String?) -> String {
        if let first = items.first(where: { $0.kind == .user })?.text {
            return ChatSummary.truncate(ChatSummary.plainText(first), to: 48)
        }
        return agentName ?? "New Chat"
    }

    var preview: String {
        ChatSummary.preview(of: items.map { ChatRecord.Item(kind: $0.kind.rawValue, text: $0.text) })
    }

    // MARK: Sending

    func send(_ text: String, context: ChatTurnContext) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        if isResponding { stop() }
        items.append(ChatItem(kind: .user, text: text))
        lastActivity = Date()
        workspace = context.scope.root
        onChange?(self)

        let system: String
        if let agent = context.agent {
            system = AgentPrompts.system(for: agent, participants: [agent], roster: context.roster, workspace: context.scope.root)
        } else {
            system = AgentPrompts.generic
        }
        let request = AgentTurnRequest(model: model, systemPrompt: system, history: history, prompt: text, scope: context.scope)
        let author = context.agent?.id
        isResponding = true
        task = Task { [weak self] in
            var textItems: [String: UUID] = [:]
            var toolItems: [String: UUID] = [:]
            do {
                for try await event in context.transport.run(request) {
                    guard let self else { return }
                    self.apply(event, author: author, textItems: &textItems, toolItems: &toolItems)
                }
            } catch is CancellationError {
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.items.append(ChatItem(kind: .error, text: error.localizedDescription, status: .failed))
            }
            guard let self else { return }
            self.finishTurn()
        }
    }

    private func apply(_ event: AgentEvent, author: UUID?, textItems: inout [String: UUID], toolItems: inout [String: UUID]) {
        switch event {
        case .text(let key, let delta):
            if let id = textItems[key], let index = items.firstIndex(where: { $0.id == id }) {
                items[index].text += delta
            } else {
                let item = ChatItem(kind: .assistant, text: delta, status: .running, author: author)
                textItems[key] = item.id
                items.append(item)
            }
        case .toolStarted(let key, let label):
            let item = ChatItem(kind: .tool, text: label, status: .running, author: author)
            toolItems[key] = item.id
            items.append(item)
        case .toolUpdated(let key, let label, let path):
            if let id = toolItems[key], let index = items.firstIndex(where: { $0.id == id }) {
                items[index].text = label
                if let path { items[index].path = path }
            }
        case .toolFinished(let key, let failed):
            if let id = toolItems[key], let index = items.firstIndex(where: { $0.id == id }) {
                items[index].status = failed ? .failed : .done
            }
        case .history(let history):
            self.history = history
        }
        lastActivity = Date()
    }

    private func finishTurn() {
        for index in items.indices where items[index].status == .running {
            items[index].status = items[index].kind == .tool ? .failed : .done
        }
        isResponding = false
        task = nil
        lastActivity = Date()
        onChange?(self)
    }

    func stop() {
        task?.cancel()
        task = nil
        finishTurn()
    }

    // MARK: Storage

    var record: ChatRecord {
        let threadKey = agentID?.uuidString ?? ChatRecord.genericThread
        return ChatRecord(
            id: id, backend: ChatRecord.claudeAPIBackend, lastActivity: lastActivity, isUnread: isUnread,
            items: items.map { ChatRecord.Item(id: $0.id, kind: $0.kind.rawValue, text: $0.text,
                                               status: $0.status == .running ? "done" : $0.status.rawValue,
                                               url: $0.path.flatMap { path in workspace?.appendingPathComponent(path) },
                                               author: $0.author) },
            threads: [threadKey: ChatRecord.Thread(history: history.isEmpty ? nil : history)],
            participants: agentID.map { [$0] }, workspace: workspace, model: model)
    }

    convenience init(record: ChatRecord) {
        self.init(id: record.id, agentID: record.participants?.first, model: ClaudeModel.named(record.model).id)
        workspace = record.workspace
        lastActivity = record.lastActivity
        isUnread = record.isUnread
        items = record.items.map { item in
            var path: String?
            if let url = item.url, let workspace = record.workspace {
                path = FileScope(root: workspace).relativePath(of: url)
            }
            return ChatItem(id: item.id, kind: ChatItem.Kind(rawValue: item.kind) ?? .assistant, text: item.text,
                            status: ChatItem.Status(rawValue: item.status) ?? .done, path: path, author: item.author)
        }
        let threadKey = agentID?.uuidString ?? ChatRecord.genericThread
        history = record.threads[threadKey]?.history ?? []
    }
}
