import Foundation
import CatalogCore

/// One transcript entry as the chat screen shows it.
struct ChatItem: Identifiable, Equatable {
    enum Kind: String { case user, assistant, tool, error, permission }
    enum Status: String { case running, done, failed }

    var id = UUID()
    var kind: Kind
    var text: String
    /// Permission cards: the outcome ("Allowed once", "Denied · “…”").
    var detail: String?
    var status: Status = .done
    /// A file to open from a tool row, relative to the folder.
    var path: String?
    /// The agent that wrote it (nil: the user or the generic assistant).
    var author: UUID?
    /// Its message's number in the chat's log (docs/multi-agent.md).
    var seq: Int?
    /// A permission card's request.
    var permission: PermissionAsk?
    /// What a tool call changed, for the "Edited X" chip, diff and undo.
    var change: FileChange?
    /// Photos and files the user attached.
    var attachments: [ChatAttachment] = []
    /// Errors: the thread whose failed turn Retry runs again (this launch only).
    var retryThread: String?
    /// Errors: the key is missing or was rejected (offers Settings).
    var needsKey = false

    var isPass: Bool {
        guard kind == .assistant, author != nil else { return false }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return !text.isEmpty && AgentPrompts.pass.hasPrefix(text)
    }
}

/// A photo or file attached to a message: a local file (a photo saved in
/// the app's attachments folder, or a file in the picked folder).
struct ChatAttachment: Identifiable, Hashable {
    enum Kind: String { case image, pdf, document, file }
    var url: URL
    var kind: Kind
    /// For files in the picked folder: the path agents use.
    var folderPath: String?
    var id: URL { url }
    /// The folder path, else the file's name (without the storage prefix `ChatStore.storeAttachment` adds).
    var name: String {
        if let folderPath { return folderPath }
        let stored = url.lastPathComponent
        if stored.count > 37, UUID(uuidString: String(stored.prefix(36))) != nil, stored.dropFirst(36).first == "-" {
            return String(stored.dropFirst(37))
        }
        return stored
    }

    static func kind(of url: URL) -> Kind {
        switch FileKind.classify(url) {
        case .image: .image
        case .pdf: .pdf
        case .markdown, .text: .document
        default: .file
        }
    }

    /// What Claude receives: images downscaled to JPEG, PDFs as documents,
    /// small text files inline. Other folder files are named in the message
    /// for the agent to read; anything else is described as unreadable.
    func load() -> AgentAttachment? {
        guard let data = try? CoordinatedFiles.read(url) else { return nil }
        switch kind {
        case .image:
            return AgentImage.jpeg(data).map { .image(name: name, jpeg: $0) }
        case .pdf:
            return AgentPDF.problem(data) == nil ? .pdf(name: name, data: data) : nil
        case .document, .file:
            // A file in the folder is read with the tools, by path.
            guard folderPath == nil, data.count <= 200_000, let text = String(data: data, encoding: .utf8) else { return nil }
            return .text(name: name, text: text)
        }
    }
}

/// Where a turn runs: the transport, the folder, everyone in it, and the
/// remembered permission rules.
struct ChatTurnContext {
    var transport: AgentTransport
    var scope: FileScope
    /// Everyone in the folder (`agent-memories/`).
    var roster: [AgentProfile]
    var permissions: PermissionStore?
}

/// One participant's model session in a chat: the generic assistant's (no
/// profile) or an agent's. Ported from the Mac's `AgentThread`: the chat's
/// transcript is shared; what each thread has read of it (`cursor`), what
/// waits for it (`inbox`, `pendingHuman`) and its API history are its own.
@MainActor @Observable
final class ChatThread {
    let agentID: UUID?
    var cursor = 0
    /// Who has @mentioned it since its last turn.
    var inbox: [UUID] = []
    /// The user wrote to it while it was busy (`true`: named it, or it's alone with the user).
    var pendingHuman: Bool?
    /// The user cut off its last turn; the next prompt says so.
    var wasInterrupted = false
    /// A note for the next turn (continuing after iOS suspended it).
    var followUp: String?
    var lifecycle = TurnLifecycle()
    /// The latest item its running turn added, for the typing indicator.
    var activeItem: UUID?
    var history: [JSONValue] = []

    @ObservationIgnored var task: Task<Void, Never>?
    @ObservationIgnored var turnItems: [UUID] = []
    /// User items whose attachments this thread has been sent.
    @ObservationIgnored var sentAttachments: Set<UUID> = []
    /// The last turn's start, for Retry: where its cursor and history were, and why it ran.
    @ObservationIgnored var lastTurn: (cursor: Int, history: [JSONValue], reason: AgentTurnPrompt.Reason)?

    init(agentID: UUID?) {
        self.agentID = agentID
    }

    var key: String { agentID?.uuidString ?? ChatRecord.genericThread }
    var isRunning: Bool { lifecycle.isRunning }

    var record: ChatRecord.Thread {
        ChatRecord.Thread(history: history.isEmpty ? nil : history, cursor: cursor, inbox: inbox.isEmpty ? nil : inbox,
                          interrupted: wasInterrupted ? true : nil,
                          suspended: lifecycle.canContinue || lifecycle.isRunning ? true : nil)
    }

    convenience init(agentID: UUID?, record: ChatRecord.Thread?) {
        self.init(agentID: agentID)
        history = record?.history ?? []
        cursor = record?.cursor ?? 0
        inbox = record?.inbox ?? []
        wasInterrupted = record?.interrupted ?? false
        lifecycle = TurnLifecycle.restored(wasRunning: false, suspended: record?.suspended == true)
    }
}

/// One chat: a shared transcript and the threads that write to it. With no
/// participants the generic assistant answers; otherwise the chat's agents
/// do, routed as on the Mac (ported from `AgentConversation`, rules in
/// docs/multi-agent.md): a message goes to the agents it @mentions, else to
/// all; an agent hands work to another by @mentioning it in its reply,
/// which wakes that agent (never interrupting it); the answer comes back
/// into the same transcript, where everyone reads it; at most 8
/// agent-triggered turns per message from the user.
@MainActor @Observable
final class ChatSession: Identifiable {
    let id: UUID
    private(set) var items: [ChatItem] = []
    /// Agent ids, in the order added. Empty: the generic assistant answers.
    private(set) var participants: [UUID] = []
    /// The folder the agents live in, fixed by the first one added.
    private(set) var workspace: URL?
    var model: String {
        didSet { if model != oldValue { onChange?(self) } }
    }
    var lastActivity: Date
    var isUnread = false
    var pinned = false {
        didSet { if pinned != oldValue { onChange?(self) } }
    }
    /// A name the user gave the chat.
    var customTitle: String? {
        didSet { if customTitle != oldValue { onChange?(self) } }
    }
    let generic = ChatThread(agentID: nil)
    private(set) var threads: [UUID: ChatThread] = [:]

    /// Everyone in the folder, as of the latest turn (names for the log).
    @ObservationIgnored private(set) var roster: [AgentProfile] = []
    /// The latest context a turn ran with: pings and continues reuse it.
    @ObservationIgnored private(set) var latestContext: ChatTurnContext?
    /// Agent-triggered turns since the user last wrote.
    @ObservationIgnored private(set) var hops = 0
    static let hopBudget = 8
    @ObservationIgnored private var nextSeq = 0
    /// Permission cards waiting, by item id.
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<PermissionAnswer, Never>] = [:]
    /// Called when the chat should be saved.
    @ObservationIgnored var onChange: ((ChatSession) -> Void)?
    /// A thread's turn ended (`reply`: it said something), or a card needs the user.
    @ObservationIgnored var onEvent: ((ChatSession, ChatEvent) -> Void)?

    enum ChatEvent {
        case replied(author: UUID?, text: String)
        case needsApproval(author: UUID?, title: String)
    }

    init(id: UUID = UUID(), agents: [UUID] = [], workspace: URL? = nil, model: String) {
        self.id = id
        self.model = model
        participants = agents
        self.workspace = workspace?.standardizedFileURL
        lastActivity = Date()
        for agent in agents { threads[agent] = ChatThread(agentID: agent) }
    }

    // MARK: Reading

    var visibleItems: [ChatItem] { items.filter { !$0.isPass && !($0.kind == .assistant && $0.text.isEmpty) } }

    var isResponding: Bool { allThreads.contains(where: \.isRunning) }
    var allThreads: [ChatThread] { [generic] + participants.compactMap { threads[$0] } }
    /// Threads iOS cut off, which the chat offers to continue.
    var suspendedThreads: [ChatThread] { allThreads.filter(\.lifecycle.canContinue) }
    var awaitingApproval: Bool { items.contains { $0.kind == .permission && $0.status == .running } }
    var isGroup: Bool { participants.count > 1 }

    func thread(for agent: UUID?) -> ChatThread {
        guard let agent else { return generic }
        if let thread = threads[agent] { return thread }
        let thread = ChatThread(agentID: agent)
        threads[agent] = thread
        return thread
    }

    func thread(key: String) -> ChatThread? {
        key == ChatRecord.genericThread ? generic : UUID(uuidString: key).flatMap { threads[$0] }
    }

    func profile(_ id: UUID?, in roster: [AgentProfile]) -> AgentProfile? { id.flatMap { id in roster.first { $0.id == id } } }

    /// An agent deleted from the folder still shows, as "Removed agent".
    func name(of id: UUID, in roster: [AgentProfile]) -> String { profile(id, in: roster)?.name ?? "Removed agent" }

    /// The user's title, else the first thing they said, else who's in it.
    func title(roster: [AgentProfile]) -> String {
        if let customTitle, !customTitle.isEmpty { return customTitle }
        if let first = items.first(where: { $0.kind == .user })?.text, !first.isEmpty {
            return ChatSummary.truncate(ChatSummary.plainText(first), to: 48)
        }
        return participants.isEmpty ? "Claude" : ChatLog.list(participants.map { name(of: $0, in: roster) })
    }

    var preview: String {
        ChatSummary.preview(of: items.filter { !$0.isPass }.map { ChatRecord.Item(kind: $0.kind.rawValue, text: $0.text) })
    }

    // MARK: Participants

    /// Joins `agent` (the first one fixes the chat's folder). Its thread
    /// starts at cursor 0, so its first turn catches up on the chat so far.
    func addParticipant(_ agent: UUID, workspace: URL) {
        guard !participants.contains(agent) else { return }
        if self.workspace == nil { self.workspace = workspace.standardizedFileURL }
        participants.append(agent)
        _ = thread(for: agent)
        onChange?(self)
    }

    /// Stops the agent and takes it out; with none left the generic assistant answers again.
    func removeParticipant(_ agent: UUID) {
        participants.removeAll { $0 == agent }
        if let thread = threads[agent] {
            thread.pendingHuman = nil
            thread.inbox.removeAll()
            cancel(thread)
        }
        onChange?(self)
    }

    // MARK: Routing

    /// The user's message, to the agents it @mentions, else to every
    /// participant, else to the generic assistant. A target still replying
    /// is cut off first. The hop budget starts over.
    func send(_ text: String, attachments: [ChatAttachment] = [], context: ChatTurnContext) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        use(context)
        let live = liveParticipants
        let mentioned = AgentMentions.mentioned(in: text, among: live.map { ($0.id, $0.name) })
        let targets = live.isEmpty ? [generic] : (mentioned.isEmpty ? live.map(\.id) : mentioned).map { thread(for: $0) }
        // What a target being cut off has said comes before the message in the log.
        for thread in targets where thread.isRunning { seal(thread) }
        if workspace == nil { workspace = context.scope.root }
        lastActivity = Date()
        isUnread = false
        items.append(ChatItem(kind: .user, text: text, seq: takeSeq(), attachments: attachments))
        hops = 0
        for thread in targets {
            // A turn iOS cut off is superseded by the new message.
            if thread.lifecycle.canContinue { thread.followUp = AgentTurnPrompt.continueNote }
            request(thread, direct: live.count <= 1 || !mentioned.isEmpty)
        }
        for profile in live where !targets.contains(where: { $0.agentID == profile.id }) { schedule(thread(for: profile.id)) }
        onChange?(self)
    }

    /// Stops every thread and drops queued mentions; what they haven't read stays unread.
    func stop() {
        for thread in allThreads {
            thread.pendingHuman = nil
            thread.inbox.removeAll()
            thread.followUp = nil
            if thread.isRunning {
                thread.wasInterrupted = true
                cancel(thread)
            }
        }
    }

    /// Continues a turn iOS cut off (the "tap to continue" row).
    func continueTurn(_ thread: ChatThread, context: ChatTurnContext? = nil) {
        guard thread.lifecycle.canContinue else { return }
        if let context { use(context) }
        thread.followUp = AgentTurnPrompt.continueNote
        schedule(thread)
    }

    /// Dismisses the "interrupted" row without continuing.
    func dismissContinue(_ thread: ChatThread) {
        guard thread.lifecycle.canContinue else { return }
        thread.lifecycle.stopByUser()
        onChange?(self)
    }

    /// Runs a failed turn again from where it started (the error's Retry).
    func retry(_ item: ChatItem, context: ChatTurnContext? = nil) {
        guard let key = item.retryThread, let thread = thread(key: key), thread.lifecycle.canRetry, !thread.isRunning,
              let last = thread.lastTurn else { return }
        if let context { use(context) }
        items.removeAll { $0.id == item.id }
        thread.cursor = last.cursor
        thread.history = last.history
        startTurn(thread, reason: last.reason)
    }

    private var liveParticipants: [AgentProfile] { participants.compactMap { profile($0, in: roster) } }

    private func use(_ context: ChatTurnContext) {
        latestContext = context
        roster = context.roster
    }

    /// The user wrote to `thread`. If it's replying, that turn is cancelled
    /// and the new one starts once it has actually finished.
    private func request(_ thread: ChatThread, direct: Bool) {
        thread.pendingHuman = direct || thread.pendingHuman == true
        if thread.isRunning {
            thread.wasInterrupted = true
            cancel(thread)
        } else {
            schedule(thread)
        }
    }

    /// Starts `thread`'s next turn if it's free and has one: the user's
    /// message, a continuation, or mentions while the hop budget lasts.
    private func schedule(_ thread: ChatThread) {
        guard !thread.isRunning else { return }
        if let agent = thread.agentID, !participants.contains(agent) || profile(agent, in: roster) == nil {
            thread.pendingHuman = nil
            thread.inbox.removeAll()
            return
        }
        var reason = AgentTurnPrompt.Reason(human: thread.pendingHuman, interrupted: thread.wasInterrupted, note: thread.followUp)
        if reason.human == nil && reason.note == nil {
            guard !thread.inbox.isEmpty, hops < Self.hopBudget else { return }
            hops += 1
        }
        var seen = Set<UUID>()
        reason.mentionedBy = thread.inbox.filter { seen.insert($0).inserted }.map { name(of: $0, in: roster) }
        thread.pendingHuman = nil
        thread.inbox.removeAll()
        thread.followUp = nil
        startTurn(thread, reason: reason)
    }

    /// The chat's log from message `cursor` on, leaving out `thread`'s own.
    func messages(from cursor: Int, for thread: ChatThread) -> [AgentTurnPrompt.Message] {
        var texts: [Int: (name: String, parts: [String])] = [:]
        for item in items {
            guard let seq = item.seq, seq >= cursor else { continue }
            let own = thread.agentID.map { item.author == $0 } ?? (item.kind == .assistant && item.author == nil)
            guard !own, !item.isPass else { continue }
            let name = item.kind == .user ? "User" : item.author.map { self.name(of: $0, in: roster) } ?? "Assistant"
            var text = item.text
            if !item.attachments.isEmpty {
                text += (text.isEmpty ? "" : "\n") + "(Attached: " + item.attachments.map(\.name).joined(separator: ", ") + ")"
            }
            texts[seq, default: (name, [])].parts.append(text)
        }
        return texts.keys.sorted().map { AgentTurnPrompt.Message(name: texts[$0]!.name, text: texts[$0]!.parts.joined(separator: "\n\n")) }
    }

    /// Numbers what `thread`'s running turn has said so far as its message.
    private func seal(_ thread: ChatThread) {
        let ids = Set(thread.turnItems)
        let indices = items.indices.filter { ids.contains(items[$0].id) && items[$0].kind == .assistant && items[$0].seq == nil
            && !items[$0].isPass && !items[$0].text.isEmpty }
        guard !indices.isEmpty else { return }
        let seq = takeSeq()
        for index in indices { items[index].seq = seq }
    }

    private func takeSeq() -> Int {
        defer { nextSeq += 1 }
        return nextSeq
    }

    // MARK: Turns

    private func startTurn(_ thread: ChatThread, reason: AgentTurnPrompt.Reason) {
        guard let context = latestContext else { return }
        let profile = profile(thread.agentID, in: roster)
        let unseen = messages(from: thread.cursor, for: thread)
        // The generic assistant's plain turn is just the question.
        let question = profile == nil && unseen.count == 1 && unseen[0].name == "User" && !reason.interrupted && reason.note == nil
            ? unseen[0].text : nil
        let body = question ?? AgentTurnPrompt.body(unseen, reason: reason)
        // Attachments of messages it hasn't been sent yet.
        let attaching = items.filter { $0.kind == .user && ($0.seq ?? -1) >= thread.cursor && !$0.attachments.isEmpty
            && !thread.sentAttachments.contains($0.id) }
        thread.sentAttachments.formUnion(attaching.map(\.id))
        let attachments = attaching.flatMap(\.attachments)

        thread.lastTurn = (thread.cursor, thread.history, reason)
        thread.cursor = nextSeq
        thread.lifecycle.start()
        thread.wasInterrupted = false
        thread.turnItems = []
        thread.activeItem = nil

        let scope = context.scope
        let live = liveParticipants
        let system = profile.map { AgentPrompts.system(for: $0, participants: live, roster: roster, workspace: scope.root) }
            ?? AgentPrompts.generic
        let rules = context.permissions?.rules(folder: scope.root, agent: thread.agentID) ?? []
        let key = thread.key
        let approve: AgentApprover = { [weak self] ask in
            await self?.askPermission(ask, threadKey: key) ?? .deny(note: nil)
        }
        let agentFolder = profile.map { scope.relativePath(of: $0.directory) }
        let model = profile?.model.map { ClaudeModel.named($0).id } ?? model
        let history = thread.history
        let author = thread.agentID
        thread.task = Task { [weak self] in
            var textItems: [String: UUID] = [:]
            var toolItems: [String: UUID] = [:]
            var cancelled = false
            do {
                let loaded = await Task.detached(priority: .userInitiated) { attachments.compactMap { $0.load() } }.value
                let request = AgentTurnRequest(model: model, systemPrompt: system, history: history, prompt: body, scope: scope,
                                               agentID: author, agentName: profile?.name, agentFolder: agentFolder,
                                               attachments: loaded, approve: approve, rules: rules)
                for try await event in context.transport.run(request) {
                    guard let self else { return }
                    self.apply(event, thread: thread, textItems: &textItems, toolItems: &toolItems)
                }
                cancelled = Task.isCancelled
            } catch is CancellationError {
                cancelled = true
            } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
                cancelled = true
            } catch {
                cancelled = Task.isCancelled
                if !cancelled, let self { self.failed(thread, error) }
            }
            self?.finishTurn(thread, cancelled: cancelled)
        }
    }

    private func failed(_ thread: ChatThread, _ error: Error) {
        thread.lifecycle.fail(error)
        // iOS cut it off: the "continue" row says so instead of an error.
        guard case .failed(let message, let retryable) = thread.lifecycle.state else { return }
        let needsKey = (error as? AgentError).map { $0 == .needsKey || $0 == .invalidKey } ?? false
        append(ChatItem(kind: .error, text: message, status: .failed, author: thread.agentID,
                        retryThread: retryable ? thread.key : nil, needsKey: needsKey), to: thread)
    }

    private func apply(_ event: AgentEvent, thread: ChatThread, textItems: inout [String: UUID], toolItems: inout [String: UUID]) {
        let author = thread.agentID
        switch event {
        case .text(let key, let delta):
            if let id = textItems[key], let index = index(of: id) {
                items[index].text += delta
            } else {
                let item = ChatItem(kind: .assistant, text: delta, status: .running, author: author)
                textItems[key] = item.id
                append(item, to: thread)
            }
        case .toolStarted(let key, let label):
            guard toolItems[key] == nil else { return }
            let item = ChatItem(kind: .tool, text: label, status: .running, author: author)
            toolItems[key] = item.id
            append(item, to: thread)
        case .toolUpdated(let key, let label, let path):
            if let id = toolItems[key], let index = index(of: id) {
                items[index].text = label
                if let path { items[index].path = path }
            }
        case .toolChange(let key, let change):
            if let id = toolItems[key], let index = index(of: id) { items[index].change = change }
        case .toolFinished(let key, let failed):
            if let id = toolItems[key], let index = index(of: id) {
                items[index].status = failed ? .failed : .done
                if failed { items[index].path = nil }
            }
        case .history(let history):
            thread.history = history
        }
        lastActivity = Date()
    }

    private func append(_ item: ChatItem, to thread: ChatThread) {
        items.append(item)
        thread.turnItems.append(item.id)
        thread.activeItem = item.id
    }

    private func index(of id: UUID) -> Int? { items.lastIndex { $0.id == id } }

    /// Wraps up a turn: stopped steps marked, a pass dropped, the reply
    /// numbered into the log, and (unless cut off) its @mentions of other
    /// participants delivered as pings: that's the handoff. Then whatever
    /// waits for the thread runs.
    private func finishTurn(_ thread: ChatThread, cancelled: Bool) {
        let ids = Set(thread.turnItems)
        // Cards still waiting are answered: the run is over.
        resolveWaiting(for: ids)
        var updated = items
        for index in updated.indices where ids.contains(updated[index].id) {
            if updated[index].status == .running {
                if updated[index].kind == .assistant {
                    updated[index].status = .done
                } else {
                    updated[index].status = .failed
                    if updated[index].kind == .permission { updated[index].detail = "Stopped" }
                }
            }
        }
        updated.removeAll { ids.contains($0.id) && ($0.isPass || $0.kind == .assistant && $0.text.isEmpty) }
        let reply = updated.indices.filter { ids.contains(updated[$0].id) && updated[$0].kind == .assistant }
        let unnumbered = reply.filter { updated[$0].seq == nil }
        if !unnumbered.isEmpty {
            let seq = takeSeq()
            for index in unnumbered { updated[index].seq = seq }
        }
        items = updated
        closeOutHistory(thread)
        if thread.lifecycle.isRunning {
            if cancelled { thread.lifecycle.stopByUser() } else { thread.lifecycle.finish() }
        }
        thread.task = nil
        thread.activeItem = nil
        let text = reply.map { updated[$0].text }.joined(separator: "\n\n")
        if !cancelled, let author = thread.agentID {
            let others = liveParticipants.filter { $0.id != author }
            for agent in AgentMentions.mentioned(in: text, among: others.map { ($0.id, $0.name) }) {
                let target = self.thread(for: agent)
                target.inbox.append(author)
                schedule(target)
            }
        }
        if !text.isEmpty { onEvent?(self, .replied(author: thread.agentID, text: text)) }
        lastActivity = Date()
        schedule(thread)
        onChange?(self)
    }

    /// A cancelled tool round leaves tool_use blocks without results; the
    /// API would reject the next turn, so close them out.
    private func closeOutHistory(_ thread: ChatThread) {
        guard let last = thread.history.last?.any as? [String: Any], last["role"] as? String == "assistant",
              let content = last["content"] as? [[String: Any]] else { return }
        let pending = content.filter { $0["type"] as? String == "tool_use" }.compactMap { $0["id"] as? String }
        guard !pending.isEmpty else { return }
        let results: [[String: Any]] = pending.map { ["type": "tool_result", "tool_use_id": $0, "content": "Stopped.", "is_error": true] }
        thread.history.append(JSONValue(["role": "user", "content": results] as [String: Any]))
    }

    /// Cancels a thread's running turn; cards it waits on are answered first, or it would never end.
    private func cancel(_ thread: ChatThread) {
        resolveWaiting(for: Set(thread.turnItems))
        thread.task?.cancel()
    }

    // MARK: Background

    /// iOS is about to suspend the app: running turns are cut off, their
    /// partial replies kept, and the chat offers to continue them.
    func suspendRunningTurns() {
        for thread in allThreads where thread.isRunning {
            thread.lifecycle.backgroundTimeExpired()
            cancel(thread)
        }
    }

    func enteredBackground() { for thread in allThreads { thread.lifecycle.enteredBackground() } }
    func enteredForeground() { for thread in allThreads { thread.lifecycle.enteredForeground() } }

    // MARK: Permissions

    /// Shows `ask` as `threadKey`'s card and waits for the user.
    private func askPermission(_ ask: PermissionAsk, threadKey: String) async -> PermissionAnswer {
        guard let thread = thread(key: threadKey), thread.isRunning, !Task.isCancelled else { return .deny(note: nil) }
        let item = ChatItem(kind: .permission, text: ask.title, status: .running, author: thread.agentID, permission: ask)
        append(item, to: thread)
        onEvent?(self, .needsApproval(author: thread.agentID, title: ask.title))
        onChange?(self)
        return await withCheckedContinuation { continuation in
            waiting[item.id] = continuation
        }
    }

    /// The user answered card `id`.
    func resolvePermission(_ id: UUID, _ answer: PermissionAnswer) {
        guard let index = index(of: id), items[index].status == .running else { return }
        items[index].status = answer.allows ? .done : .failed
        items[index].detail = answer.detail
        if case .always(let rule) = answer, let store = latestContext?.permissions, let scope = latestContext?.scope {
            store.add(rule, folder: scope.root, agent: items[index].author)
        }
        waiting.removeValue(forKey: id)?.resume(returning: answer)
        onChange?(self)
    }

    private func resolveWaiting(for ids: Set<UUID>) {
        for id in ids where waiting[id] != nil {
            if let index = index(of: id) {
                items[index].status = .failed
                items[index].detail = "Stopped"
            }
            waiting.removeValue(forKey: id)?.resume(returning: .deny(note: "The turn was stopped."))
        }
    }

    // MARK: Undo

    /// Undoes one tool call's file change, if the file is still as the agent left it.
    func undoChange(of id: UUID, scope: FileScope) throws {
        guard let index = index(of: id), let change = items[index].change else { return }
        try change.undo(in: scope)
        items[index].change?.undone = true
        onChange?(self)
    }

    // MARK: Storage

    var record: ChatRecord {
        var threads = [ChatRecord.genericThread: generic.record]
        for (agent, thread) in self.threads { threads[agent.uuidString] = thread.record }
        return ChatRecord(
            id: id, backend: ChatRecord.claudeAPIBackend, lastActivity: lastActivity, isUnread: isUnread,
            items: items.map { item in
                var status = item.status.rawValue, detail = item.detail
                if item.status == .running {
                    status = item.kind == .assistant ? "done" : "failed"
                    if item.kind != .assistant { detail = "Stopped" }
                }
                let media = item.attachments.map { ChatRecord.Media(url: $0.url, kind: $0.kind.rawValue) }
                return ChatRecord.Item(id: item.id, kind: item.kind.rawValue, text: item.text, detail: detail, status: status,
                                       url: item.path.flatMap { path in workspace?.appendingPathComponent(path) },
                                       media: media.isEmpty ? nil : media, author: item.author, seq: item.seq,
                                       permission: item.permission, change: item.change)
            },
            threads: threads, participants: participants.isEmpty ? nil : participants, workspace: workspace, model: model,
            pinned: pinned ? true : nil, title: customTitle)
    }

    convenience init(record: ChatRecord) {
        self.init(id: record.id, model: ClaudeModel.named(record.model).id)
        workspace = record.workspace
        participants = record.participants ?? []
        lastActivity = record.lastActivity
        isUnread = record.isUnread
        pinned = record.pinned ?? false
        customTitle = record.title
        let scope = record.workspace.map(FileScope.init(root:))
        var loaded = record.items.compactMap { saved -> ChatItem? in
            guard let kind = ChatItem.Kind(rawValue: saved.kind) else { return nil }
            var item = ChatItem(id: saved.id, kind: kind, text: saved.text, detail: saved.detail,
                                status: ChatItem.Status(rawValue: saved.status) ?? .done,
                                path: saved.url.flatMap { url in scope?.relativePath(of: url) }, author: saved.author, seq: saved.seq,
                                permission: saved.permission, change: saved.change)
            item.attachments = (saved.media ?? []).map { media in
                ChatAttachment(url: media.url, kind: ChatAttachment.Kind(rawValue: media.kind) ?? .file,
                               folderPath: scope.flatMap { $0.contains(media.url) ? $0.relativePath(of: media.url) : nil })
            }
            if item.status == .running {
                item.status = kind == .assistant ? .done : .failed
                if kind != .assistant { item.detail = "Stopped" }
            }
            return item
        }
        if !loaded.contains(where: { $0.seq != nil }) {
            let numbers = ChatLog.numbers(for: loaded.map { ($0.kind.rawValue, $0.author) })
            for index in loaded.indices { loaded[index].seq = numbers[index] }
        }
        items = loaded
        nextSeq = (items.compactMap(\.seq).max() ?? -1) + 1
        let genericRecord = record.threads[ChatRecord.genericThread]
        generic.history = genericRecord?.history ?? []
        // Before cursors, a thread had read everything.
        generic.cursor = genericRecord?.cursor ?? nextSeq
        generic.wasInterrupted = genericRecord?.interrupted ?? false
        generic.lifecycle = TurnLifecycle.restored(wasRunning: false, suspended: genericRecord?.suspended == true)
        for (key, saved) in record.threads {
            guard let agent = UUID(uuidString: key) else { continue }
            let thread = ChatThread(agentID: agent, record: saved)
            if saved.cursor == nil { thread.cursor = nextSeq }
            threads[agent] = thread
        }
        for agent in participants where threads[agent] == nil {
            let thread = ChatThread(agentID: agent)
            thread.cursor = nextSeq
            threads[agent] = thread
        }
    }
}
