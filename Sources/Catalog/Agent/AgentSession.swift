import Foundation
import AppKit

/// The app's one assistant: its conversations (each pinned to the model it
/// started with, with the agents in it) and the model picker, shared by
/// every window so a message sent in one appears, streaming, in all of
/// them. Each window attaches an `AgentSession` for what stays its own:
/// the open tab, the draft, and where tools act. Chats are saved to
/// `archive` and come back at launch.
@MainActor @Observable
final class AgentStore {
    static let shared = AgentStore(archive: .standard)

    private(set) var conversations: [AgentConversation] = []
    private(set) var current: AgentConversation
    /// The model new conversations use; the picker at the bottom.
    private(set) var backend: AgentBackend
    @ObservationIgnored private var sessions: [WeakSession] = []
    /// The window last made key: where tools act once the sending window
    /// has closed.
    @ObservationIgnored weak var frontmost: AgentSession?
    @ObservationIgnored let archive: ChatArchive?
    /// Whether the user can see the app; output arriving otherwise is unread.
    @ObservationIgnored var isAppActive: () -> Bool = { NSApp?.isActive ?? true }
    @ObservationIgnored private var pendingSaves: Set<UUID> = []
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    /// How long changes settle before a chat is written.
    static let saveDelay: TimeInterval = 1
    /// Runs every chat's turns; tests script it.
    @ObservationIgnored let runner: AgentTurnRunner

    private struct WeakSession { weak var session: AgentSession? }

    init(archive: ChatArchive? = nil, runner: AgentTurnRunner = DefaultAgentTurnRunner()) {
        self.archive = archive
        self.runner = runner
        let backend = AgentBackend.preferred
        self.backend = backend
        let saved = (archive?.loadAll() ?? []).compactMap(AgentConversation.init(record:))
        if let latest = saved.first {
            conversations = saved
            current = latest
            self.backend = latest.backend
        } else {
            current = AgentConversation(backend: backend)
            conversations = [current]
        }
        for conversation in conversations { conversation.store = self }
        // Until the user picks a model, follow what's available once the
        // CLIs have been checked (that finishes after launch).
        NotificationCenter.default.addObserver(forName: AgentAccounts.didChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !AgentBackend.hasChoice else { return }
                let best = AgentBackend.preferred
                guard best != self.backend else { return }
                self.backend = best
                for conversation in self.conversations where conversation.items.isEmpty { conversation.backend = best }
            }
        }
        // Coming back to the app shows the open chat's new replies.
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.current.isUnread, self.attached.contains(where: { $0.activeStyle != nil }) else { return }
                self.current.isUnread = false
                self.scheduleSave(self.current)
            }
        }
    }

    var attached: [AgentSession] { sessions.compactMap(\.session) }

    /// The chat list's order: most recently active first.
    var recent: [AgentConversation] {
        conversations.sorted { $0.lastActivity > $1.lastActivity }
    }

    func attach(_ session: AgentSession) {
        sessions.removeAll { $0.session == nil || $0.session === session }
        sessions.append(WeakSession(session: session))
    }

    /// A closing window stops being a tool target; replies it started keep
    /// streaming to the other windows.
    func detach(_ session: AgentSession) {
        sessions.removeAll { $0.session == nil || $0.session === session }
        for conversation in conversations where conversation.origin === session { conversation.origin = nil }
        if frontmost === session { frontmost = nil }
    }

    /// Sends from `session`'s window. Every window first saves its notes,
    /// since a CLI may read any open file. Sending while replies run is
    /// fine: the user interrupts the threads the message is for.
    func send(_ question: String, from session: AgentSession) {
        attached.forEach { $0.prepareToSend?() }
        guard let context = session.contextProvider?() else { return }
        current.origin = session
        current.send(question, context: context)
    }

    func stop() { current.stop() }
    func stopAll() { conversations.forEach { $0.stop() } }

    /// Starts a fresh conversation with the selected model (reusing an empty one).
    func newConversation() {
        if current.isBlank && current.backend == backend { return }
        if let empty = conversations.first(where: \.isBlank) {
            empty.backend = backend
            empty.lastActivity = Date()
            current = empty
        } else {
            let conversation = AgentConversation(backend: backend)
            conversation.store = self
            conversations.insert(conversation, at: 0)
            current = conversation
            trim()
        }
    }

    func select(_ conversation: AgentConversation) {
        current = conversation
        backend = conversation.backend
        if conversation.isUnread {
            conversation.isUnread = false
            scheduleSave(conversation)
        }
    }

    /// Picking a model applies to the current conversation while it is
    /// empty; otherwise it starts a new one (a CLI session can't switch,
    /// and Apple Intelligence can't run agents).
    func choose(_ backend: AgentBackend) {
        self.backend = backend
        AgentBackend.preferred = backend
        if current.items.isEmpty && (backend != .apple || current.participants.isEmpty) {
            current.backend = backend
        } else if current.backend != backend {
            newConversation()
        }
    }

    /// Stops and forgets the chat, deleting its file.
    func close(_ conversation: AgentConversation) {
        conversation.stop()
        conversations.removeAll { $0 === conversation }
        pendingSaves.remove(conversation.id)
        archive?.delete(conversation.id)
        if conversations.isEmpty {
            let fresh = AgentConversation(backend: backend)
            fresh.store = self
            conversations = [fresh]
        }
        if current === conversation { select(recent[0]) }
    }

    // MARK: Unread and saving

    /// Whether output arriving in a chat goes unseen: it isn't the chat
    /// open in the windows, or the app is in the background.
    static func isUnseen(isCurrent: Bool, hasWindows: Bool, appActive: Bool) -> Bool {
        !isCurrent || !hasWindows || !appActive
    }

    /// The assistant wrote to `conversation` (called as it streams).
    func conversationReceivedOutput(_ conversation: AgentConversation) {
        conversation.lastActivity = Date()
        if !conversation.isUnread,
           Self.isUnseen(isCurrent: conversation === current, hasWindows: !attached.isEmpty, appActive: isAppActive()) {
            conversation.isUnread = true
        }
        scheduleSave(conversation)
    }

    /// Writes `conversation` once changes have settled for `saveDelay`.
    func scheduleSave(_ conversation: AgentConversation) {
        guard archive != nil else { return }
        pendingSaves.insert(conversation.id)
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.flush() } }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.saveDelay, execute: work)
    }

    /// Writes `conversation` now (its reply finished).
    func save(_ conversation: AgentConversation) {
        pendingSaves.remove(conversation.id)
        write(conversation)
    }

    /// Writes every chat with unsaved changes.
    func flush() {
        saveWork?.cancel()
        saveWork = nil
        let ids = pendingSaves
        pendingSaves.removeAll()
        for conversation in conversations where ids.contains(conversation.id) { write(conversation) }
    }

    /// Empty chats aren't kept on disk.
    private func write(_ conversation: AgentConversation) {
        guard let archive, conversations.contains(where: { $0 === conversation }) else { return }
        if conversation.items.isEmpty {
            archive.delete(conversation.id)
        } else {
            archive.save(conversation.record)
        }
    }

    /// Keeps at most `ChatArchive.maxChats` chats, dropping the least
    /// recently active idle ones.
    private func trim() {
        guard conversations.count > ChatArchive.maxChats else { return }
        for conversation in recent.reversed() where conversations.count > ChatArchive.maxChats {
            guard conversation !== current, !conversation.isResponding else { continue }
            conversations.removeAll { $0 === conversation }
            pendingSaves.remove(conversation.id)
            archive?.delete(conversation.id)
        }
    }

    /// Scripting (test mode only): one chat per transcript file (a folder
    /// gives each `.json` file in it, by name). The first is the current
    /// and most recent chat. Agents named in them come from `workspace`.
    func loadTranscripts(_ urls: [URL], workspace: URL? = nil) {
        guard AppState.isTesting else { return }
        var files: [URL] = []
        for url in urls {
            var isFolder: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
                let contents = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
                files += contents.filter { $0.pathExtension == "json" }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            } else {
                files.append(url)
            }
        }
        let now = Date()
        for (offset, file) in files.enumerated() {
            let conversation: AgentConversation
            if offset == 0, current.items.isEmpty {
                conversation = current
            } else {
                conversation = AgentConversation(backend: backend)
                conversation.store = self
                conversations.append(conversation)
            }
            conversation.lastActivity = now.addingTimeInterval(-Double(offset) * 60)
            conversation.loadTranscript(file, workspace: workspace)
            if offset == 0 { select(conversation) }
            scheduleSave(conversation)
        }
    }
}

/// One window's side of the shared assistant: the tab context every
/// message carries (so the assistant follows the user across tabs), the
/// unsent draft, focus, and the window's handlers for opening things.
@MainActor @Observable
final class AgentSession {
    let store: AgentStore
    /// The open tab, shown in the panel header.
    var contextLabel = ""
    var contextKind: AgentContext.Kind = .home
    var workingDirectory: URL = AgentSession.defaultDirectory
    /// The folder open in the window, if any: agents live there.
    var workspaceRoot: URL?
    /// The unsent message, shared by the floating and docked panels.
    var draft = "" {
        didSet { if draft != oldValue { conversationSelected = false } }
    }
    /// The panel on screen, which alone takes focus requests.
    @ObservationIgnored var activeStyle: AgentPanel.Style? {
        didSet { if activeStyle != oldValue { conversationSelected = false } }
    }
    /// ⌘A selected the whole conversation; its messages show highlighted.
    var conversationSelected = false {
        didSet { if !conversationSelected { selection.stopWatching() } }
    }
    @ObservationIgnored private(set) lazy var selection = ConversationSelection(session: self)
    /// Bumped to focus the input field.
    private(set) var focusRequest = 0
    /// Bumped to open the chat list (scripting).
    private(set) var chatListRequest = 0
    /// Bumped to open the agent picker (scripting).
    private(set) var agentPickerRequest = 0

    @ObservationIgnored var contextProvider: (() -> AgentContext)?
    /// Saves unsaved notes so the assistant reads what the user sees.
    @ObservationIgnored var prepareToSend: (() -> Void)?
    @ObservationIgnored var openFile: ((URL) -> Void)?
    @ObservationIgnored var openArticle: ((String, LinkTarget) -> Void)?

    static var defaultDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
    }

    init(store: AgentStore? = nil) {
        self.store = store ?? .shared
        self.store.attach(self)
    }

    var conversations: [AgentConversation] { store.conversations }
    var current: AgentConversation { store.current }
    var backend: AgentBackend { store.backend }
    var items: [AgentConversation.Item] { current.items }
    var isResponding: Bool { current.isResponding }
    /// Where the current chat's agents come from: its own workspace once
    /// it has one (it may be another window's), else this window's folder.
    var agentWorkspace: URL? { current.workspace ?? workspaceRoot }

    func requestFocus() { focusRequest += 1 }
    func requestChatList() { chatListRequest += 1 }
    func requestAgentPicker() { agentPickerRequest += 1 }

    /// Scripting (`--chat-details`): which agent's work details to open
    /// ("crowd", "assistant", or an agent's name).
    struct WorkDetailsRequest: Equatable {
        var target: String
        var id = UUID()
    }
    private(set) var workDetailsRequest: WorkDetailsRequest?
    func requestWorkDetails(_ target: String) { workDetailsRequest = WorkDetailsRequest(target: target) }

    func send(_ question: String) { store.send(question, from: self) }
    func stop() { store.stop() }
    func newConversation() { store.newConversation(); requestFocus() }
    func select(_ conversation: AgentConversation) { store.select(conversation); requestFocus() }
    func choose(_ backend: AgentBackend) { store.choose(backend); requestFocus() }
    func close(_ conversation: AgentConversation) { store.close(conversation) }
}

