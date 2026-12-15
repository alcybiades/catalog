import Foundation
import CatalogCore

/// Every chat on this device, saved as the Mac's chat JSON (`ChatRecord`,
/// via `ChatArchive`) in the app's own Application Support. Chats are app
/// state on the Mac too (not in the workspace), so they don't sync through
/// the folder; see docs/ios.md. Also the folder's agents (read and edited
/// in the Mac's format) and the remembered permission rules.
@MainActor @Observable
final class ChatStore {
    private(set) var sessions: [ChatSession] = []
    /// The agents defined in the picked folder (`agent-memories/`).
    private(set) var agents: [AgentProfile] = []
    /// The chat on screen, if any (its replies aren't unread).
    var visibleChat: UUID?
    /// The app is active (not in the background or behind the app switcher).
    var appActive = true
    @ObservationIgnored let archive: ChatArchive
    @ObservationIgnored let permissions: PermissionStore
    /// Where photos attached to messages are kept.
    @ObservationIgnored let attachmentsDirectory: URL
    /// Builds the context turns run in (set by `AppModel`).
    @ObservationIgnored var contextProvider: (() -> ChatTurnContext)?
    /// A chat needs the user while they're away (a reply, an approval card).
    @ObservationIgnored var onAttention: ((ChatSession, ChatSession.ChatEvent) -> Void)?

    init(archive: ChatArchive, permissions: PermissionStore? = nil, attachments: URL? = nil) {
        self.archive = archive
        let base = archive.directory.deletingLastPathComponent()
        self.permissions = permissions ?? PermissionStore(directory: base.appendingPathComponent("AgentPermissions", isDirectory: true))
        attachmentsDirectory = attachments ?? base.appendingPathComponent("Attachments", isDirectory: true)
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
        session.onEvent = { [weak self] session, event in self?.handle(event, in: session) }
    }

    /// A reply or card in a chat the user isn't looking at marks it unread
    /// (and, in the background, posts a notification).
    private func handle(_ event: ChatSession.ChatEvent, in session: ChatSession) {
        let onScreen = appActive && visibleChat == session.id
        guard !onScreen else { return }
        session.isUnread = true
        save(session)
        onAttention?(session, event)
    }

    /// Pinned first, then most recently active.
    var sorted: [ChatSession] {
        sessions.sorted { $0.pinned != $1.pinned ? $0.pinned : $0.lastActivity > $1.lastActivity }
    }

    var unreadCount: Int { sessions.filter(\.isUnread).count }

    func session(_ id: UUID) -> ChatSession? { sessions.first { $0.id == id } }

    func agent(_ id: UUID?) -> AgentProfile? { id.flatMap { id in agents.first { $0.id == id } } }

    /// A chat with these agents (none: the generic assistant). With one
    /// agent, the agent's own model if it has one.
    @discardableResult
    func newChat(agents chosen: [AgentProfile], workspace: URL?, model: String) -> ChatSession {
        let model = chosen.count == 1 ? (chosen[0].model.map { ClaudeModel.named($0).id } ?? model) : model
        let session = ChatSession(agents: chosen.map(\.id), workspace: chosen.isEmpty ? nil : workspace, model: model)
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
        guard !session.items.isEmpty || session.customTitle != nil else { return }
        archive.save(session.record)
    }

    func markRead(_ session: ChatSession) {
        guard session.isUnread else { return }
        session.isUnread = false
        save(session)
    }

    // MARK: Background

    func enteredBackground() {
        appActive = false
        sessions.forEach { $0.enteredBackground() }
        sessions.forEach(save)
    }

    func enteredForeground() {
        appActive = true
        sessions.forEach { $0.enteredForeground() }
        if let visibleChat, let session = session(visibleChat) { markRead(session) }
    }

    /// Background time is up: cut off running turns (kept, with "continue").
    func suspendRunningTurns() {
        for session in sessions where session.isResponding {
            session.suspendRunningTurns()
            save(session)
        }
        archive.waitForWrites()
    }

    var isAnyResponding: Bool { sessions.contains(where: \.isResponding) }

    // MARK: Agents

    /// Rereads the folder's agents (off the main thread: iCloud may download them).
    func reloadAgents(in folder: URL?) async {
        guard let folder else { agents = []; return }
        let loaded = await Task.detached(priority: .userInitiated) { AgentProfiles.load(workspace: folder) }.value
        if loaded != agents { agents = loaded }
    }

    @discardableResult
    func createAgent(name: String, instructions: String, tagline: String?, avatar: Data?, model: String?, in folder: URL) async throws -> AgentProfile {
        let existing = agents
        let profile = try await Task.detached(priority: .userInitiated) {
            try AgentProfiles.create(name: name, instructions: instructions, tagline: tagline, avatar: avatar, model: model,
                                     in: folder, existing: existing)
        }.value
        await reloadAgents(in: folder)
        return profile
    }

    func updateAgent(_ profile: AgentProfile, instructions: String?, tagline: String?, avatar: Data?, model: String??, in folder: URL) async throws {
        _ = try await Task.detached(priority: .userInitiated) {
            try AgentProfiles.update(profile, instructions: instructions, tagline: tagline, avatar: avatar, model: model)
        }.value
        await reloadAgents(in: folder)
    }

    func deleteAgent(_ profile: AgentProfile, in folder: URL) async throws {
        try await Task.detached(priority: .userInitiated) { try AgentProfiles.delete(profile) }.value
        await reloadAgents(in: folder)
    }

    // MARK: Attachments

    /// Keeps a photo's bytes for the chat (so the transcript shows it after relaunch).
    func storeAttachment(_ data: Data, name: String) throws -> URL {
        try FileManager.default.createDirectory(at: attachmentsDirectory, withIntermediateDirectories: true)
        let url = attachmentsDirectory.appendingPathComponent(UUID().uuidString + "-" + name)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        return url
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
