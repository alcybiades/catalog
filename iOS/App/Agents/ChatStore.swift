import Foundation
import CatalogCore

/// Every chat on this device, saved as the Mac's chat JSON (`ChatRecord`,
/// via `ChatArchive`) in the app's own Application Support. Chats are app
/// state on the Mac too (not in the workspace), so they don't sync through
/// the folder; see docs/ios.md.
@MainActor @Observable
final class ChatStore {
    private(set) var sessions: [ChatSession] = []
    /// The agents defined in the picked folder (`agent-memories/`).
    private(set) var agents: [AgentProfile] = []
    @ObservationIgnored let archive: ChatArchive

    init(archive: ChatArchive) {
        self.archive = archive
    }

    static func standardDirectory() -> URL {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return support.appendingPathComponent("Catalog/Chats", isDirectory: true)
    }

    func load() {
        sessions = archive.loadAll().map(ChatSession.init(record:))
        sessions.forEach(attach)
    }

    private func attach(_ session: ChatSession) {
        session.onChange = { [weak self] session in self?.save(session) }
    }

    /// Most recently active first.
    var sorted: [ChatSession] { sessions.sorted { $0.lastActivity > $1.lastActivity } }

    func session(_ id: UUID) -> ChatSession? { sessions.first { $0.id == id } }

    func agent(_ id: UUID?) -> AgentProfile? { id.flatMap { id in agents.first { $0.id == id } } }

    @discardableResult
    func newChat(agent: AgentProfile?, model: String) -> ChatSession {
        let session = ChatSession(agentID: agent?.id, model: model)
        attach(session)
        sessions.insert(session, at: 0)
        return session
    }

    func delete(_ session: ChatSession) {
        session.stop()
        sessions.removeAll { $0.id == session.id }
        archive.delete(session.id)
    }

    func save(_ session: ChatSession) {
        // An empty chat isn't worth a file until something is said.
        guard !session.items.isEmpty else { return }
        archive.save(session.record)
    }

    func markRead(_ session: ChatSession) {
        guard session.isUnread else { return }
        session.isUnread = false
        save(session)
    }

    /// Rereads the folder's agents (off the main thread: iCloud may download them).
    func reloadAgents(in folder: URL?) async {
        guard let folder else { agents = []; return }
        let loaded = await Task.detached(priority: .userInitiated) { AgentProfiles.load(workspace: folder) }.value
        if loaded != agents { agents = loaded }
    }

    /// Stages records directly (test fixtures).
    func stage(_ records: [ChatRecord]) {
        for record in records {
            archive.save(record)
        }
        archive.waitForWrites()
        load()
    }
}
