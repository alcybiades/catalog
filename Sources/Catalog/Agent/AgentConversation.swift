import Foundation
import AppKit
import CryptoKit

/// One chat: a shared transcript and the threads that write to it. With
/// no participants the generic assistant answers, exactly as before agents;
/// otherwise the chat's agents do, routed by the rules in
/// docs/multi-agent.md. Each thread keeps its own model session (Claude
/// Code and Codex resume theirs by id; the API thread keeps the history),
/// and several may stream into the transcript at once, each updating only
/// the items it added.
@MainActor @Observable
final class AgentConversation: Identifiable {
    struct Item: Identifiable, Equatable {
        /// `permission`: a card asking the user (see `AgentPermissionRun`).
        enum Kind: String, Equatable { case user, assistant, tool, error, permission }
        enum Status: String, Equatable { case running, done, failed }
        var id = UUID()
        var kind: Kind
        var text: String
        /// User messages: what was open. Tools: the outcome.
        var detail: String?
        var status: Status = .done
        var url: URL?
        /// Images and videos shown with the item: from a tool's result, or
        /// referenced in a reply.
        var media: [AgentMedia] = []
        /// The agent that wrote it; nil for the user and the generic assistant.
        var author: UUID?
        /// Its message's number in the chat's log (see `messages(from:for:)`),
        /// set once the message is complete.
        var seq: Int?
        /// A permission card's request. Its status is `running` while it
        /// waits, `done` once allowed and `failed` once denied or stopped;
        /// `detail` says which.
        var permission: PermissionAsk?
        /// Tool steps: the tool's name ("Read", "mcp__server__tool", Codex's
        /// "command_execution") and its input as saved (`AgentHeadline.storedInput`).
        var tool: String?
        var input: String?
        /// Tool steps: what the status row says while it runs ("Reading Hero.md").
        var headline: String?
        /// Assistant text: a working note (narration before a tool call,
        /// shown only in the steps) rather than a message; nil while it is
        /// held undecided, and in chats saved before the rule.
        var narration: Bool?
        /// The turn that added it, for the details view (nil in older chats).
        var turn: UUID?
        /// How long that turn ran, in seconds, once it has ended.
        var elapsed: TimeInterval?

        /// An agent's reply that is, so far, `[[pass]]` or the start of it:
        /// hidden while it streams, dropped when the turn ends.
        /// An error item's `detail` when it is a notice (an MCP server needs
        /// signing in) rather than a turn that failed.
        static let noticeDetail = "notice"

        var isPass: Bool {
            guard kind == .assistant, author != nil else { return false }
            return AgentPrompt.pass.hasPrefix(text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// Stable across launches: the chat's file name.
    let id: UUID
    /// Fixed once the conversation has messages.
    var backend: AgentBackend
    private(set) var items: [Item] = [] {
        didSet { itemsChanged() }
    }
    /// Agent ids, in the order added. Empty: the generic assistant answers.
    private(set) var participants: [UUID] = []
    /// The folder the agents live in and work from, fixed by the first one added.
    private(set) var workspace: URL?
    /// The generic assistant's session.
    let generic = AgentThread(agentID: nil)
    /// Each agent's session, kept after it leaves in case it comes back.
    private(set) var threads: [UUID: AgentThread] = [:]
    /// When a message was last sent or received: the chat list's order.
    var lastActivity: Date
    /// Replies arrived while the chat wasn't on screen.
    var isUnread = false
    @ObservationIgnored weak var store: AgentStore?
    /// The window the latest message came from: its tab is the one the
    /// context described, and its tools open files there.
    @ObservationIgnored weak var origin: AgentSession?
    /// Runs this chat's turns, in place of the store's (tests).
    @ObservationIgnored var runner: AgentTurnRunner?

    /// Agent-triggered turns since the user last wrote.
    @ObservationIgnored private(set) var hops = 0
    /// At most this many turns start from mentions per message from the
    /// user; the rest wait in inboxes until the user writes again.
    static let hopBudget = 8
    /// A staged transcript (scripting) shows as responding without a turn.
    private var staged = false
    @ObservationIgnored private var lastContextKey: String?
    /// What the user's latest message carried: turns that mentions start use it too.
    @ObservationIgnored private var latestContext: AgentContext?
    /// The next message's number in the log.
    @ObservationIgnored private var nextSeq = 0

    init(backend: AgentBackend, id: UUID = UUID(), lastActivity: Date = Date()) {
        self.backend = backend
        self.id = id
        self.lastActivity = lastActivity
    }

    private func itemsChanged() {
        guard let store else { return }
        if isResponding {
            store.conversationReceivedOutput(self)
        } else {
            store.scheduleSave(self)
        }
    }

    /// Any thread is working.
    var isResponding: Bool { staged || generic.isRunning || threads.values.contains { $0.isRunning } }

    /// The agents working right now.
    var runningAgents: Set<UUID> { Set(threads.values.filter(\.isRunning).compactMap(\.agentID)) }

    /// No messages and no agents: a new session can reuse it.
    var isBlank: Bool { items.isEmpty && participants.isEmpty }

    private var turnRunner: AgentTurnRunner { runner ?? store?.runner ?? DefaultAgentTurnRunner() }

    // MARK: Participants

    /// The roster of the chat's workspace.
    var roster: AgentRoster? { workspace.map(AgentRoster.roster(for:)) }

    func profile(_ id: UUID) -> AgentProfile? { roster?.agent(id: id) }

    /// Participants whose agent still exists, in order; deleted ones sit out.
    var liveParticipants: [AgentProfile] { participants.compactMap(profile) }

    /// An agent deleted from the workspace still shows, as "Removed agent".
    func name(of id: UUID) -> String { profile(id)?.name ?? "Removed agent" }

    /// "Cartographer and Chronicler".
    var participantNames: String { Self.list(participants.map(name(of:))) }

    func thread(for agent: UUID) -> AgentThread {
        if let thread = threads[agent] { return thread }
        let thread = AgentThread(agentID: agent)
        threads[agent] = thread
        return thread
    }

    /// Adds the agent, or removes it if it's in the chat.
    func toggleParticipant(_ agent: UUID, workspace: URL) {
        if participants.contains(agent) { removeParticipant(agent) } else { addParticipant(agent, workspace: workspace) }
    }

    /// Joins `agent` from `workspace`, which the first agent fixes as the
    /// chat's. A new thread's cursor is 0, so its first turn catches up on
    /// the chat so far; the generic assistant is no longer addressed.
    func addParticipant(_ agent: UUID, workspace: URL) {
        guard !participants.contains(agent), backend != .apple else { return }
        if self.workspace == nil { self.workspace = workspace.standardizedFileURL }
        participants.append(agent)
        _ = thread(for: agent)
        store?.scheduleSave(self)
    }

    /// Stops the agent and takes it out; with none left the generic assistant answers again.
    func removeParticipant(_ agent: UUID) {
        participants.removeAll { $0 == agent }
        if let thread = threads[agent] {
            thread.pendingHuman = nil
            thread.inbox.removeAll()
            thread.task?.cancel()
        }
        store?.scheduleSave(self)
    }

    // MARK: Routing

    /// The user's message. It goes to the agents it @mentions, else to
    /// every participant, else to the generic assistant; a target that is
    /// still replying is cut off first. The hop budget starts over, so
    /// mentions left waiting by the last message get their turns too.
    func send(_ question: String, context: AgentContext) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { return }
        staged = false
        let live = liveParticipants
        let mentioned = AgentMentions.mentioned(in: question, among: live.map { ($0.id, $0.name) })
        let targets = live.isEmpty ? [generic] : (mentioned.isEmpty ? live.map(\.id) : mentioned).map(thread(for:))
        // What a target being cut off has said comes before the message in the log.
        for thread in targets where thread.isRunning { seal(thread) }
        let key = Self.key(for: context)
        lastActivity = Date()
        isUnread = false
        items.append(Item(kind: .user, text: question, detail: key == lastContextKey ? nil : context.label, seq: takeSeq()))
        lastContextKey = key
        latestContext = context
        hops = 0
        for thread in targets { request(thread, direct: live.count <= 1 || !mentioned.isEmpty) }
        for profile in live where !targets.contains(where: { $0.agentID == profile.id }) { schedule(thread(for: profile.id)) }
    }

    /// Stops every thread and drops the turns mentions had queued. What
    /// they haven't read stays unread, for their next turn.
    func stop() {
        staged = false
        for thread in [generic] + threads.values { stop(thread) }
    }

    /// Stops one thread (the details popover's Stop): its turn, and what
    /// waited for it. The row says "Stopping…" until the run has ended.
    func stop(_ thread: AgentThread) {
        thread.pendingHuman = nil
        thread.inbox.removeAll()
        thread.followUp = nil
        guard thread.isRunning else { return }
        thread.wasInterrupted = true
        if let task = thread.task {
            thread.isStopping = true
            task.cancel()
        } else {
            // A staged turn (scripting) has no run to wait for.
            finishTurn(thread, cancelled: true, directory: workspace ?? AgentSession.defaultDirectory)
        }
    }

    /// Runs `thread` again after its turn failed (the failure note's Retry).
    func retry(_ thread: AgentThread, failure: String) {
        guard !thread.isRunning else { return }
        thread.followUp = Self.joined(thread.followUp, "Your previous turn stopped with an error (\(failure)). Try again.")
        schedule(thread)
    }

    /// The thread that writes `author`'s items (nil: the generic assistant).
    func threadFor(author: UUID?) -> AgentThread { author.map(thread(for:)) ?? generic }

    /// The user wrote to `thread`. If it's replying, that turn is cancelled
    /// and the new one starts once it has actually finished.
    private func request(_ thread: AgentThread, direct: Bool) {
        thread.pendingHuman = direct || thread.pendingHuman == true
        if thread.isRunning {
            thread.wasInterrupted = true
            thread.task?.cancel()
        } else {
            schedule(thread)
        }
    }

    /// Starts `thread`'s next turn if it's free and has one: the user's
    /// message, or mentions while the hop budget lasts. Mentions never
    /// interrupt; a busy agent gets them when its turn ends.
    private func schedule(_ thread: AgentThread) {
        guard !thread.isRunning else { return }
        if let agent = thread.agentID, !participants.contains(agent) || profile(agent) == nil {
            thread.pendingHuman = nil
            thread.inbox.removeAll()
            return
        }
        var reason = AgentTurnPrompt.Reason(human: thread.pendingHuman, interrupted: thread.wasInterrupted)
        // Access granted for the next turn, or a blocked step the user allowed: continue.
        reason.note = thread.followUp
        if reason.human == nil && reason.note == nil {
            guard !thread.inbox.isEmpty, hops < Self.hopBudget else { return }
            hops += 1
        }
        var seen = Set<UUID>()
        reason.mentionedBy = thread.inbox.filter { seen.insert($0).inserted }.map(name(of:))
        thread.followUp = nil
        thread.pendingHuman = nil
        thread.inbox.removeAll()
        startTurn(thread, reason: reason)
    }

    /// The chat's log from message `cursor` on, leaving out `thread`'s own:
    /// complete messages in order, an agent's turn (its text split around
    /// tool rows) counting as one.
    func messages(from cursor: Int, for thread: AgentThread) -> [AgentTurnPrompt.Message] {
        var texts: [Int: (name: String, parts: [String])] = [:]
        for item in items {
            guard let seq = item.seq, seq >= cursor else { continue }
            let own = thread.agentID.map { item.author == $0 } ?? (item.kind == .assistant && item.author == nil)
            guard !own else { continue }
            let name = item.kind == .user ? "User" : item.author.map(name(of:)) ?? "Assistant"
            texts[seq, default: (name, [])].parts.append(item.text)
        }
        return texts.keys.sorted().map { AgentTurnPrompt.Message(name: texts[$0]!.name, text: texts[$0]!.parts.joined(separator: "\n\n")) }
    }

    /// Numbers what `thread`'s running turn has said so far as its message.
    private func seal(_ thread: AgentThread) {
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

    private func startTurn(_ thread: AgentThread, reason: AgentTurnPrompt.Reason) {
        let profile = thread.agentID.flatMap(profile)
        var context = latestContext ?? AgentContext(kind: .home, title: "Catalog", workingDirectory: workspace ?? AgentSession.defaultDirectory)
        // Agents work in their workspace, whatever the window has open.
        if profile != nil, let workspace {
            context.workingDirectory = workspace
            // Nothing from a workspace the agent's repository isn't in.
            context.scope(toRepository: workspace)
        }
        let unseen = messages(from: thread.cursor, for: thread)
        // The generic assistant's plain turn reads as it always has: just the question.
        let question = profile == nil && unseen.count == 1 && unseen[0].name == "User" && !reason.interrupted && reason.note == nil
            ? unseen[0].text : nil
        let body = question ?? AgentTurnPrompt.body(unseen, reason: reason)
        thread.cursor = nextSeq
        thread.began()
        let backend = backend
        thread.task = Task { [weak self] in
            guard let self else { return }
            do {
                if backend == .apple {
                    guard profile == nil else { throw AssistantError.api(AgentBackend.agentsUnsupported) }
                    if let reason = AppleAssistant.unavailableReason { throw AssistantError.appleUnavailable(reason) }
                    try await runApple(thread, context: context)
                } else {
                    try await runModel(thread, profile: profile, body: body, context: context)
                }
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch {
                if !Task.isCancelled { append(Item(kind: .error, text: error.localizedDescription, author: thread.agentID), to: thread) }
            }
            finishTurn(thread, cancelled: Task.isCancelled, directory: context.workingDirectory)
        }
    }

    /// Wraps up a turn: stopped steps marked, a pass dropped, the reply
    /// numbered into the log, and (unless cut off) its @mentions of other
    /// participants delivered as pings. Then whatever waits for the thread runs.
    private func finishTurn(_ thread: AgentThread, cancelled: Bool, directory: URL) {
        let ids = Set(thread.turnItems)
        // Cards the run was waiting on: the run is over, so they're answered (denied) now.
        for item in items where ids.contains(item.id) && item.kind == .permission && item.status == .running && item.permission?.kind != .blocked {
            AgentPermissionBroker.shared.resume(item.id, .deny(note: nil), cancelling: true)
        }
        // The turn's last segment is always a message.
        decideNarration(thread, toolFollows: false)
        let elapsed = thread.turn.map { Date().timeIntervalSince($0.started) }
        var updated = items
        for index in updated.indices where ids.contains(updated[index].id) {
            updated[index].elapsed = elapsed
            // A blocked step's card stays answerable after the turn.
            if updated[index].status == .running && updated[index].permission?.kind != .blocked {
                updated[index].status = .failed
                updated[index].detail = "Stopped"
            }
            // Media the replies mention, once their text is complete.
            if updated[index].kind == .assistant && updated[index].media.isEmpty {
                updated[index].media = AgentMediaParser.references(inText: updated[index].text, directory: directory)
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
        thread.ended()
        if !cancelled, let author = thread.agentID {
            let text = reply.map { updated[$0].text }.joined(separator: "\n\n")
            let others = liveParticipants.filter { $0.id != author }
            for agent in AgentMentions.mentioned(in: text, among: others.map { ($0.id, $0.name) }) {
                let target = self.thread(for: agent)
                target.inbox.append(author)
                schedule(target)
            }
        }
        schedule(thread)
        store?.save(self)
    }

    /// A cancelled tool round leaves tool_use blocks without results; the
    /// API would reject the next turn, so close them out.
    private func closeOutHistory(_ thread: AgentThread) {
        guard let last = thread.history.last, last["role"] as? String == "assistant",
              let content = last["content"] as? [[String: Any]] else { return }
        let pending = content.filter { $0["type"] as? String == "tool_use" }.compactMap { $0["id"] as? String }
        guard !pending.isEmpty else { return }
        thread.history.append(["role": "user", "content": pending.map {
            ["type": "tool_result", "tool_use_id": $0, "content": "Stopped by the user.", "is_error": true] as [String: Any]
        }])
    }

    private func append(_ item: Item, to thread: AgentThread) {
        var item = item
        item.turn = thread.turn?.id
        // Whatever follows a held text segment while it's short makes it a working note.
        if item.kind == .tool || item.kind == .permission { decideNarration(thread, toolFollows: true) }
        items.append(item)
        thread.turnItems.append(item.id)
        thread.activeItem = item.id
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }

    /// Resumes the CLI's session; when the CLI no longer has it (a chat
    /// from an earlier launch, or another folder), starts a fresh one.
    private func runModel(_ thread: AgentThread, profile: AgentProfile?, body: String, context: AgentContext) async throws {
        var context = context
        // Sandboxed scripting (CLIs): the workspace, else the open note's
        // folder (which becomes the working directory), else scratch only.
        var scripting: AgentScripting.Plan?
        if backend.isCLI, AgentScripting.isEnabled {
            let scratch = AgentScripting.scratchParent.appendingPathComponent(thread.scratchName, isDirectory: true)
            try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            let planned = AgentScripting.plan(for: context, backend: backend, agent: profile != nil, scratch: scratch)
            scripting = planned.plan
            context.workingDirectory = planned.directory
        }
        defer { if let scripting { AgentScripting.removeScratch(scripting.scratch) } }
        var systemPrompt: String
        if let profile, let workspace {
            // Rebuilt every turn, so edits to the agent, the roster or the chat apply.
            systemPrompt = AgentPrompt.system(for: profile, participants: liveParticipants, roster: roster?.agents ?? [], workspace: workspace)
        } else {
            systemPrompt = backend == .claudeAPI ? AgentPrompt.system : AgentCLIPrompt.instructions
        }
        // The editor window's tools: how to use them, or that this model can't.
        if let tools = context.windowTools { systemPrompt += "\n\n" + tools.instructions(backend) }
        let scriptingNote = AgentScripting.instructions(scripting, backend: backend)
        if !scriptingNote.isEmpty { systemPrompt += "\n\n" + scriptingNote }
        // What the agent can reach, and request_access for more.
        systemPrompt += "\n\n" + AgentPrompt.accessInstructions(backend)
        let isCLI = backend != .claudeAPI
        if isCLI { try FileManager.default.createDirectory(at: context.workingDirectory, withIntermediateDirectories: true) }
        let resuming = thread.cliSessionID != nil
        do {
            try await runTurn(thread, body: body, context: context, systemPrompt: systemPrompt, scripting: scripting)
        } catch AssistantError.api(let message) where isCLI && resuming && AgentCLISession.isMissing(message) && thread.turnItems.isEmpty {
            thread.resetSession()
            try await runTurn(thread, body: body, context: context, systemPrompt: systemPrompt, scripting: scripting)
        }
    }

    private func runTurn(_ thread: AgentThread, body: String, context: AgentContext, systemPrompt: String,
                         scripting: AgentScripting.Plan? = nil) async throws {
        var images: [URL] = []
        if context.kind == .image, let url = context.fileURL {
            if backend.isCodex || backend == .claudeAPI && thread.sentImages.insert(url.path).inserted { images = [url] }
        }
        // The API gets an open PDF once per thread (again if it changes);
        // the CLIs read it from disk.
        var documents: [URL] = []
        if backend == .claudeAPI, context.kind == .pdf, let url = context.fileURL, AgentDocument.problem(url) == nil,
           thread.sentImages.insert(Self.documentKey(url)).inserted {
            documents = [url]
        }
        let contextBlock = backend == .claudeAPI ? contextText(context, thread: thread, attachedPDF: !documents.isEmpty)
            : cliContextText(context, thread: thread, systemPrompt: systemPrompt)
        var request = AgentTurnRequest(backend: backend, prompt: contextBlock + "\n\n" + body, systemPrompt: systemPrompt,
                                       sessionID: thread.cliSessionID, history: thread.history,
                                       directory: context.workingDirectory, extraDirectory: Self.extraDirectory(context),
                                       images: images, documents: documents, openFile: context.fileURL) { [weak self] url in
            (self?.origin ?? self?.store?.frontmost)?.openFile?(url)
        }
        if AgentWindowTools.supports(backend) { request.windowTools = context.windowTools }
        request.scripting = scripting
        // Approval cards and request_access, for this run only.
        let permissions = permissionRun(for: thread, folder: context.workingDirectory, backend: backend, sandboxed: scripting != nil, plan: scripting)
        request.permissions = permissions
        defer { permissions.close() }
        var textItems: [String: UUID] = [:]
        var toolItems: [String: UUID] = [:]
        var failure: String?
        let author = thread.agentID
        try await turnRunner.run(request) { [weak self] event in
            guard let self else { return }
            switch event {
            case .session(let id):
                thread.cliSessionID = id
            case .history(let history):
                thread.history = history
            case .text(let key, let delta):
                if let id = textItems[key] {
                    update(id) { $0.text += delta; Self.settleLength(&$0) }
                } else {
                    var item = Item(kind: .assistant, text: delta, author: author)
                    Self.settleLength(&item)
                    textItems[key] = item.id
                    append(item, to: thread)
                    holdSegment(item.id)
                }
            case .fullText(let key, let text):
                if let id = textItems[key] {
                    update(id) { $0.text = text; Self.settleLength(&$0) }
                } else {
                    var item = Item(kind: .assistant, text: text, author: author)
                    Self.settleLength(&item)
                    textItems[key] = item.id
                    append(item, to: thread)
                    holdSegment(item.id)
                }
            case .toolCall(let key, let name, let input):
                if let id = toolItems[key] {
                    update(id) {
                        $0.tool = name
                        $0.input = AgentHeadline.storedInput(input)
                        $0.headline = AgentHeadline.headline(tool: name, input: input, servers: Self.serverNames(name)) ?? $0.headline
                    }
                }
            case .reasoning(let text):
                thread.reasoning = text
            case .toolStarted(let key, let label):
                guard toolItems[key] == nil else { return }
                let item = Item(kind: .tool, text: label, status: .running, author: author)
                toolItems[key] = item.id
                append(item, to: thread)
            case .toolUpdated(let key, let label, let url):
                if let id = toolItems[key] { update(id) { $0.text = label; $0.url = url ?? $0.url } }
            case .toolFinished(let key, let failed, let changedFiles):
                if let id = toolItems[key] {
                    update(id) {
                        $0.status = failed ? .failed : .done
                        $0.text = Self.pastTense($0.text)
                        if failed { $0.url = nil }
                    }
                }
                // The CLI wrote files itself: refresh open notes and the sidebar.
                if changedFiles { NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: [:]) }
            case .toolMedia(let key, let media):
                if let id = toolItems[key] { update(id) { $0.media = media } }
            case .mcpStatus(let states):
                MCPStore.shared.record(cliStatus: states)
                for (key, state) in states.sorted(by: { $0.key < $1.key }) where state == "needs-auth" || state == "failed" {
                    // Only Catalog's servers: the user's own Claude Code ones are theirs to manage.
                    guard let name = MCPStore.shared.displayName(forKey: key), thread.reportedServers.insert(key).inserted else { continue }
                    append(Item(kind: .error, text: state == "needs-auth"
                        ? "\(name) needs you to sign in. Choose Sign In beside it in Settings (⌘,) → integrations."
                        : "\(name) couldn’t connect. Check it in Settings (⌘,) → integrations.", detail: Item.noticeDetail, author: author), to: thread)
                }
            case .willModify(let url):
                NotificationCenter.default.post(name: .agentWillModifyFile, object: nil, userInfo: ["url": url])
            case .failure(let message):
                failure = message
            case .blocked(let ask):
                showBlocked(ask, thread: thread, folder: context.workingDirectory)
            }
        }
        if backend != .claudeAPI { NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: [:]) }
        if let failure { throw AssistantError.api(failure) }
    }

    /// MCP servers' display names for a tool's headline ("Krea · Generate image").
    private static func serverNames(_ tool: String) -> [String: String] {
        guard tool.hasPrefix("mcp__"), let key = tool.dropFirst(5).components(separatedBy: "__").first,
              let name = MCPStore.shared.displayName(forKey: key) else { return [:] }
        return [key: name]
    }

    // MARK: Narration (docs/multi-agent.md, "Quiet chat")

    /// How long a new text segment is held before it shows (tests shorten it).
    @ObservationIgnored var narrationHold: TimeInterval = AgentNarration.hold

    /// A held segment that grows past the limit is a message.
    private static func settleLength(_ item: inout Item) {
        if item.narration == nil, item.text.count >= AgentNarration.limit { item.narration = false }
    }

    /// Holds a new segment back; still undecided after the hold, it shows as a message.
    private func holdSegment(_ id: UUID) {
        let hold = narrationHold
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(hold))
            guard let self, let index = items.firstIndex(where: { $0.id == id }), items[index].narration == nil else { return }
            items[index].narration = false
        }
    }

    /// Decides `thread`'s held segment: a note if a tool call follows it
    /// while short, otherwise (or at the turn's end) a message.
    private func decideNarration(_ thread: AgentThread, toolFollows: Bool) {
        let ids = Set(thread.turnItems)
        for index in items.indices where ids.contains(items[index].id) && items[index].kind == .assistant && items[index].narration == nil {
            items[index].narration = toolFollows && !items[index].isPass
                && AgentNarration.isNoteWhenToolFollows(length: items[index].text.trimmingCharacters(in: .whitespacesAndNewlines).count)
        }
    }

    private static func pastTense(_ label: String) -> String {
        for (present, past) in [("Reading ", "Read "), ("Writing ", "Wrote "), ("Editing ", "Edited "), ("Running ", "Ran "),
                                ("Finding ", "Found "), ("Searching ", "Searched "), ("Fetching ", "Fetched "),
                                ("Updating ", "Updated "), ("Using ", "Used "), ("Loading ", "Loaded ")] where label.hasPrefix(present) {
            return past + label.dropFirst(present.count)
        }
        return label
    }

    // MARK: Permissions

    /// Folders and agents blocked cards were raised for, so their "Always" lands in the right place.
    @ObservationIgnored private var blockedScopes: [UUID: URL] = [:]

    /// A card waits for the user (a CLI's permission prompt or request_access).
    var awaitingApproval: Bool {
        items.contains { $0.kind == .permission && $0.status == .running && $0.permission?.kind != .blocked }
    }

    /// One run's permission endpoint, showing its questions in this chat as `thread`'s.
    func permissionRun(for thread: AgentThread, folder: URL, backend: AgentBackend, sandboxed: Bool,
                       plan: AgentScripting.Plan? = nil) -> AgentPermissionRun {
        AgentPermissionRun(folder: folder, agentID: thread.agentID, backend: backend, sandboxed: sandboxed, plan: plan,
                           ask: { [weak self, weak thread] ask in
                               guard let self, let thread else { return .deny(note: nil) }
                               return await self.askPermission(ask, thread: thread)
                           },
                           chatGrants: { [weak thread] in thread?.grants ?? [] },
                           grant: { [weak thread] rule, nextTurn in
                               guard let thread else { return }
                               if !thread.grants.contains(rule) { thread.grants.append(rule) }
                               if nextTurn {
                                   thread.followUp = Self.joined(thread.followUp, "The user granted access (\(rule.label)); it is in place for this turn. Continue where you left off.")
                               }
                           })
    }

    /// Shows `ask` as `thread`'s card and waits for the answer.
    func askPermission(_ ask: PermissionAsk, thread: AgentThread) async -> PermissionAnswer {
        let item = Item(kind: .permission, text: ask.title, status: .running, author: thread.agentID, permission: ask)
        append(item, to: thread)
        if let answer = AgentPermissionBroker.automatic(for: ask) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                MainActor.assumeIsolated { self?.resolvePermission(item.id, answer) }
            }
        }
        return await AgentPermissionBroker.shared.wait(for: item.id)
    }

    /// A step the sandbox or the CLI refused: a card offering to allow it and retry the turn.
    func showBlocked(_ ask: PermissionAsk, thread: AgentThread, folder: URL) {
        guard thread.blockedSubjects.insert(ask.tool + "|" + ask.subject).inserted else { return }
        let item = Item(kind: .permission, text: ask.title, status: .running, author: thread.agentID, permission: ask)
        blockedScopes[item.id] = folder
        append(item, to: thread)
    }

    /// The user answered card `id` (or a script did).
    func resolvePermission(_ id: UUID, _ answer: PermissionAnswer) {
        guard let index = items.firstIndex(where: { $0.id == id }), items[index].status == .running,
              let ask = items[index].permission else { return }
        let author = items[index].author
        switch answer {
        case .allowOnce:
            items[index].status = .done
            items[index].detail = ask.kind == .access ? "Allowed for this chat" : ask.kind == .blocked ? "Allowed for this chat · retrying" : "Allowed once"
        case .always(let rule):
            items[index].status = .done
            items[index].detail = "Always allowed: \(rule.label)" + (ask.kind == .blocked ? " · retrying" : "")
        case .deny(let note):
            items[index].status = .failed
            let note = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            items[index].detail = ask.kind == .blocked ? "Dismissed" : (note.isEmpty ? "Denied" : "Denied · “\(note)”")
        }
        guard ask.kind == .blocked else {
            AgentPermissionBroker.shared.resume(id, answer)
            return
        }
        // Blocked: grant, then run the thread again to retry.
        guard answer.allows else { return }
        let thread = author.map(thread(for:)) ?? generic
        let rule: PermissionRule?
        if case .always(let remembered) = answer {
            rule = remembered
            AgentPermissionStore.shared.add(remembered, folder: blockedScopes[id] ?? workspace ?? AgentSession.defaultDirectory, agent: author)
        } else {
            rule = ask.suggestion
        }
        if let rule, !thread.grants.contains(rule) { thread.grants.append(rule) }
        let what = rule?.label ?? ask.subject
        thread.followUp = Self.joined(thread.followUp, "Earlier this was blocked: \(ask.title) (\(ask.subject)). The user allowed it (\(what)); retry what failed.")
        schedule(thread)
    }

    private static func joined(_ first: String?, _ second: String) -> String {
        guard let first, !first.isEmpty else { return second }
        return first + " " + second
    }

    // MARK: Context

    /// The open file's folder, when it lies outside the working directory.
    private static func extraDirectory(_ context: AgentContext) -> URL? {
        guard let file = context.fileURL, [.note, .image, .pdf, .video, .audio, .model, .document, .videoProject].contains(context.kind) else { return nil }
        let folder = file.deletingLastPathComponent().standardizedFileURL
        return folder.path.hasPrefix(context.workingDirectory.standardizedFileURL.path) ? nil : folder
    }

    /// A PDF sent to a thread, by path and version, so an edited file is
    /// sent again.
    private static func documentKey(_ url: URL) -> String {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "pdf|\(url.standardizedFileURL.path)|\(modified)"
    }

    private static func key(for context: AgentContext) -> String {
        context.fileURL?.path ?? context.articleURL?.absoluteString ?? "\(context.kind)-\(context.title)"
    }

    /// The text when it is new to `thread` or changed since it last saw it.
    private static func freshText(_ body: String?, context: AgentContext, thread: AgentThread) -> String? {
        guard let body, !body.isEmpty else { return nil }
        let key = key(for: context)
        let digest = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
        guard thread.sentDigests[key] != digest else { return nil }
        thread.sentDigests[key] = digest
        return body
    }

    /// The tag around the open tab's text in a context block.
    private static func textTag(_ kind: AgentContext.Kind) -> String {
        switch kind {
        case .article: "article"
        case .videoProject: "video_project"
        case .document: "document"
        default: "note"
        }
    }

    /// A Word or Pages document, shown read-only; its text follows when it
    /// could be read.
    private static func documentLine(_ name: String, hasText: Bool) -> String {
        "Open tab: the document \(name) (shown read-only in Catalog's document viewer; "
            + (hasText ? "its text is below" : "its text isn't available") + ")"
    }

    private static func videoProjectLine(_ path: String?, title: String) -> String {
        let name = path ?? "the untitled project “\(title)” (not saved to a file yet)"
        return "Open window: Catalog's video editor, editing \(name). A project is a .cve file (JSON: settings, media, video and audio tracks of clips); the editor's state is summarised below."
    }

    /// The API's context block, plus the article or note text when it is
    /// new to the thread or has changed since it was last sent.
    private func contextText(_ context: AgentContext, thread: AgentThread, attachedPDF: Bool = false) -> String {
        let tools = AgentTools(root: context.workingDirectory, openFile: nil) { _ in }
        var lines = ["<context>", "Working directory: \(context.workingDirectory.path)"]
        if let workspace = context.workspaceSummary { lines.append(workspace) }
        switch context.kind {
        case .article:
            lines.append("Open tab: the Wikipedia article “\(context.title)” (\(context.articleURL?.absoluteString ?? ""))")
        case .note:
            let path = context.fileURL.map(tools.display) ?? "an unsaved note"
            lines.append("Open tab: the Markdown note “\(context.title)” at \(path)")
            if context.fileURL == nil {
                lines.append("(It has no file yet; you can't edit it with tools. Offer to save a copy if useful.)")
            }
        case .image:
            lines.append("Open tab: the image \(context.fileURL.map(tools.display) ?? context.title) (attached)")
        case .pdf:
            let name = context.fileURL.map(tools.display) ?? context.title
            if attachedPDF {
                lines.append("Open tab: the PDF \(name) (attached)")
            } else if let url = context.fileURL, let problem = AgentDocument.problem(url) {
                lines.append("Open tab: the PDF \(name) (not attached: \(problem))")
            } else {
                lines.append("Open tab: the PDF \(name) (attached earlier in this conversation)")
            }
        case .video, .audio:
            lines.append("Open tab: the \(context.kind == .video ? "video" : "audio file") \(context.fileURL.map(tools.display) ?? context.title) (open in Catalog's media player; not attached)")
            if let details = context.details { lines.append(details) }
        case .model:
            // A model is shown, not sent: say which file it is.
            lines.append("Open tab: the 3D model \(context.fileURL.map(tools.display) ?? context.title) (shown in Catalog's 3D viewer; not attached)")
        case .document:
            lines.append(Self.documentLine(context.fileURL.map(tools.display) ?? context.title, hasText: context.text?.isEmpty == false))
        case .videoProject:
            lines.append(Self.videoProjectLine(context.fileURL.map(tools.display), title: context.title))
        case .home, .other:
            lines.append("Open tab: \(context.title) (nothing is open)")
        }
        lines.append("</context>")
        var text = lines.joined(separator: "\n")
        if let body = context.text, !body.isEmpty {
            if let fresh = Self.freshText(body, context: context, thread: thread) {
                let tag = Self.textTag(context.kind)
                text += "\n\n<\(tag) title=\"\(context.title)\">\n\(fresh)\n</\(tag)>"
            } else {
                text += "\n(The open tab's text is unchanged since you last saw it.)"
            }
        }
        return text
    }

    /// The context block for a CLI turn. The CLIs read notes and images
    /// themselves; article text is included when new or changed. Codex
    /// gets its instructions here, in a new session and whenever they change.
    private func cliContextText(_ context: AgentContext, thread: AgentThread, systemPrompt: String) -> String {
        var lines = ["<context>", "Working directory: \(context.workingDirectory.path)"]
        if let workspace = context.workspaceSummary { lines.append(workspace) }
        switch context.kind {
        case .article:
            lines.append("Open tab: the Wikipedia article “\(context.title)” (\(context.articleURL?.absoluteString ?? ""))")
        case .note:
            if let url = context.fileURL {
                lines.append("Open tab: the Markdown note \(url.path) (saved; read it for its current text)")
            } else {
                lines.append("Open tab: an unsaved, untitled note (its text is below; it has no file yet)")
            }
        case .image:
            lines.append("Open tab: the image \(context.fileURL?.path ?? context.title)" + (backend.isCodex ? " (attached)" : " (read it to see it)"))
        case .pdf:
            lines.append("Open tab: the PDF \(context.fileURL?.path ?? context.title) (read it to see it)")
        case .video, .audio:
            lines.append("Open tab: the \(context.kind == .video ? "video" : "audio file") \(context.fileURL?.path ?? context.title) (open in Catalog's media player)")
            if let details = context.details { lines.append(details) }
        case .model:
            lines.append("Open tab: the 3D model \(context.fileURL?.path ?? context.title) (shown in Catalog's 3D viewer)")
        case .document:
            lines.append(Self.documentLine(context.fileURL?.path ?? context.title, hasText: context.text?.isEmpty == false))
        case .videoProject:
            lines.append(Self.videoProjectLine(context.fileURL?.path, title: context.title))
        case .home, .other:
            lines.append("Open tab: \(context.title) (nothing is open)")
        }
        if backend.isCodex && (thread.cliSessionID == nil || thread.sentInstructions != systemPrompt) {
            lines.append("")
            lines.append(systemPrompt)
            thread.sentInstructions = systemPrompt
        }
        lines.append("</context>")
        var text = lines.joined(separator: "\n")
        let body = context.kind == .article || context.kind == .videoProject || context.kind == .document
            || (context.kind == .note && context.fileURL == nil) ? context.text : nil
        if let fresh = Self.freshText(body, context: context, thread: thread) {
            let tag = Self.textTag(context.kind)
            text += "\n\n<\(tag) title=\"\(context.title)\">\n\(fresh)\n</\(tag)>"
        }
        return text
    }

    // MARK: Apple Intelligence

    /// The generic assistant only; agents need a model that can use tools.
    private func runApple(_ thread: AgentThread, context: AgentContext) async throws {
        let last = items.lastIndex { $0.kind == .user } ?? items.endIndex
        let question = last < items.endIndex ? items[last].text : ""
        let turns = items[..<last].compactMap { item -> ChatTurn? in
            switch item.kind {
            case .user: return ChatTurn(role: .user, text: item.text)
            case .assistant: return ChatTurn(role: .assistant, text: item.text)
            default: return nil
            }
        }
        let reply = Item(kind: .assistant, text: "")
        append(reply, to: thread)
        var source = (context.text ?? "").isEmpty ? "The reader has \(context.title) open." : context.text!
        // The window's tools aren't available on device: say so first.
        if let tools = context.windowTools { source = tools.instructions(.apple) + "\n\n" + source }
        for try await text in AppleAssistant.stream(context: source, history: Array(turns), question: question) {
            update(reply.id) { $0.text = text }
        }
    }

    // MARK: Titles

    /// The first message's first line; before one, the agents' names.
    var title: String {
        guard let first = items.first(where: { $0.kind == .user })?.text else {
            return participants.isEmpty ? "New Session" : participantNames
        }
        let line = first.split(separator: "\n").first.map(String.init) ?? first
        return line.count > 48 ? String(line.prefix(48)) + "…" : line
    }

    static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        case 2: "\(names[0]) and \(names[1])"
        default: names.dropLast().joined(separator: ", ") + " and " + names.last!
        }
    }

    // MARK: Saving

    /// The chat as saved: a running step (cut off by quitting) reads as stopped.
    var record: ChatRecord {
        var threads = [ChatRecord.genericThread: generic.record]
        for (agent, thread) in self.threads { threads[agent.uuidString] = thread.record }
        return ChatRecord(id: id, backend: backend.storageValue, lastActivity: lastActivity, isUnread: isUnread,
                          items: items.map { item in
                              var status = item.status, detail = item.detail
                              if status == .running { status = .failed; detail = "Stopped" }
                              // A working note is saved as kind "note", as iOS does.
                              let note = item.kind == .assistant && item.narration == true
                              return ChatRecord.Item(id: item.id, kind: note ? ChatRecord.noteKind : item.kind.rawValue, text: item.text, detail: detail,
                                                     status: status.rawValue, url: item.url,
                                                     media: item.media.isEmpty ? nil : item.media.map { ChatRecord.Media(url: $0.url, kind: $0.kind.rawValue) },
                                                     author: item.author, seq: item.seq, permission: item.permission,
                                                     turn: item.turn, tool: item.tool, input: item.input, elapsed: item.elapsed,
                                                     headline: item.headline, narration: item.narration == false ? false : nil)
                          },
                          threads: threads, participants: participants.isEmpty ? nil : participants, workspace: workspace)
    }

    /// A saved chat; nil when its model is unknown. Its workspace or
    /// agents may be gone: those load as removed agents.
    convenience init?(record: ChatRecord) {
        guard let backend = AgentBackend(storageValue: record.backend) else { return nil }
        self.init(backend: backend, id: record.id, lastActivity: record.lastActivity)
        isUnread = record.isUnread
        participants = record.participants ?? []
        workspace = record.workspace
        let loaded = record.items.compactMap { saved -> Item? in
            let note = saved.kind == ChatRecord.noteKind
            guard let kind = note ? .assistant : Item.Kind(rawValue: saved.kind) else { return nil }
            var item = Item(id: saved.id, kind: kind, text: saved.text, detail: saved.detail,
                            status: Item.Status(rawValue: saved.status) ?? .done, url: saved.url,
                            media: (saved.media ?? []).compactMap { media in
                                AgentMedia.Kind(rawValue: media.kind).map { AgentMedia(url: media.url, kind: $0) }
                            },
                            author: saved.author, seq: saved.seq, permission: saved.permission,
                            tool: saved.tool, input: saved.input, headline: saved.headline,
                            narration: note ? true : saved.narration, turn: saved.turn, elapsed: saved.elapsed)
            if item.status == .running {
                item.status = .failed
                item.detail = "Stopped"
            }
            return item
        }
        items = loaded.contains { $0.seq != nil } ? loaded : Self.numbered(loaded)
        nextSeq = (items.compactMap(\.seq).max() ?? -1) + 1
        let genericRecord = record.threads[ChatRecord.genericThread]
        generic.cliSessionID = genericRecord?.cliSessionID
        generic.history = (genericRecord?.history ?? []).compactMap { $0.any as? [String: Any] }
        // Before cursors, the generic session had read everything.
        generic.cursor = genericRecord?.cursor ?? nextSeq
        generic.wasInterrupted = genericRecord?.interrupted ?? false
        for (key, saved) in record.threads {
            guard let agent = UUID(uuidString: key) else { continue }
            threads[agent] = AgentThread(agentID: agent, record: saved)
        }
        for agent in participants where threads[agent] == nil { threads[agent] = AgentThread(agentID: agent) }
    }

    /// Numbers the messages of a chat saved before the log: each user
    /// message, and each run of replies from one author, is one message.
    static func numbered(_ items: [Item]) -> [Item] {
        var items = items
        var seq = -1
        var previous: Item?
        for index in items.indices where items[index].kind == .user || items[index].kind == .assistant {
            let item = items[index]
            if item.kind == .user || previous?.kind != .assistant || previous?.author != item.author { seq += 1 }
            items[index].seq = seq
            previous = item
        }
        return items
    }

    // MARK: Scripting

    /// Scripting (test mode only): shows a canned exchange, as JSON
    /// `[{"role": "user"|"assistant"|"tool", "text", "detail"?, "url"?, "media"?: [path or URL], "author"?: "Agent name"}]`
    /// (paths are relative to the JSON file; replies' own media references
    /// show too), without calling a model. The list may instead be the
    /// `"items"` of `{"minutesAgo"?: N, "unread"?: Bool, "responding"?: Bool,
    /// "participants"?: ["Agent name", …]}` to stage the chat list or a group
    /// chat; agent names resolve in `workspace`'s roster.
    func loadTranscript(_ url: URL, workspace: URL? = nil) {
        guard AppState.isTesting, let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) else { return }
        let options = json as? [String: Any] ?? [:]
        guard let entries = json as? [[String: Any]] ?? options["items"] as? [[String: Any]] else { return }
        let roster = workspace.map(AgentRoster.roster(for:))
        if let workspace, let names = options["participants"] as? [String] {
            for profile in names.compactMap({ roster?.agent(named: $0) }) { addParticipant(profile.id, workspace: workspace) }
        }
        let kinds: [String: Item.Kind] = ["user": .user, "assistant": .assistant, "tool": .tool, "error": .error, "permission": .permission]
        let folder = url.deletingLastPathComponent()
        func resolve(_ path: String) -> URL {
            path.hasPrefix("http://") || path.hasPrefix("https://") ? URL(string: path)!
                : URL(fileURLWithPath: path, relativeTo: folder).absoluteURL
        }
        var turns: [String: UUID] = [:]
        let loaded = entries.compactMap { entry -> Item? in
            guard let kind = (entry["role"] as? String).flatMap({ kinds[$0] }), let text = entry["text"] as? String else { return nil }
            var item = Item(kind: kind, text: text, detail: entry["detail"] as? String, url: (entry["url"] as? String).map(resolve))
            item.author = (entry["author"] as? String).flatMap { roster?.agent(named: $0)?.id }
            item.media = (entry["media"] as? [String] ?? []).compactMap { path in
                let target = resolve(path)
                return AgentMedia.from(target) ?? AgentMedia(url: target, kind: .image)
            }
            if kind == .assistant, item.media.isEmpty {
                item.media = AgentMediaParser.references(inText: text, directory: folder)
            }
            // A permission card: `"permission": {kind, tool, title, subject, reason, full, suggestion?}`
            // and `"status": "running"|"done"|"failed"` (running shows its buttons).
            if kind == .permission, let request = entry["permission"],
               let data = try? JSONSerialization.data(withJSONObject: request) {
                item.permission = try? JSONDecoder.permissions.decode(PermissionAsk.self, from: data)
                item.status = (entry["status"] as? String).flatMap(Item.Status.init(rawValue:)) ?? .running
            }
            stageStep(&item, entry: entry, turns: &turns)
            return item
        }
        items = Self.numbered(loaded)
        stageWorking(options["working"] as? [[String: Any]] ?? [], roster: roster, turns: &turns)
        nextSeq = (items.compactMap(\.seq).max() ?? -1) + 1
        for thread in [generic] + threads.values { thread.cursor = nextSeq }
        if let minutes = options["minutesAgo"] as? Double { lastActivity = Date().addingTimeInterval(-minutes * 60) }
        if let unread = options["unread"] as? Bool { isUnread = unread }
        if options["responding"] as? Bool == true { staged = true }
    }

    /// Scripting: an entry's step fields. `"tool"` and `"input"` name a
    /// tool step (its headline follows), `"turn": "t1"` groups entries into
    /// one turn (`"seconds": N` on any of them sets how long it took),
    /// `"narration": true|false` decides a text segment, and a tool's
    /// `"status"` may be `"running"`.
    private func stageStep(_ item: inout Item, entry: [String: Any], turns: inout [String: UUID]) {
        if let tool = entry["tool"] as? String {
            let input = entry["input"] as? [String: Any] ?? [:]
            item.tool = tool
            item.input = AgentHeadline.storedInput(input)
            item.headline = AgentHeadline.headline(tool: tool, input: input)
        }
        if item.kind == .tool, let status = (entry["status"] as? String).flatMap(Item.Status.init(rawValue:)) { item.status = status }
        if let narration = entry["narration"] as? Bool { item.narration = narration }
        if let name = entry["turn"] as? String {
            let turn = turns[name] ?? UUID()
            if let seconds = entry["seconds"] as? Double { item.elapsed = seconds }
            turns[name] = turn
            item.turn = turn
        }
    }

    /// Scripting: `"working": [{"agent"?: "Name", "headline"?: "Reading Hero.md",
    /// "steps"?: [entry…], "seconds"?: N, "stopping"?: Bool, "reasoning"?: "…"}]`
    /// shows agents (or, without "agent", the generic assistant) at work
    /// without a model: their turn began `seconds` ago, its steps so far
    /// are `steps` (tool entries), and `headline` adds a running step. A
    /// waiting card by the agent (a permission entry with status running)
    /// takes its slot. Stop ends a staged turn at once.
    private func stageWorking(_ working: [[String: Any]], roster: AgentRoster?, turns: inout [String: UUID]) {
        for entry in working {
            let agent = (entry["agent"] as? String).flatMap { roster?.agent(named: $0)?.id }
            let thread = agent.map(thread(for:)) ?? generic
            thread.stage(started: Date().addingTimeInterval(-(entry["seconds"] as? Double ?? 12)))
            var steps = (entry["steps"] as? [[String: Any]] ?? []).map { step -> Item in
                var item = Item(kind: .tool, text: step["text"] as? String ?? "", author: agent)
                stageStep(&item, entry: step, turns: &turns)
                if item.text.isEmpty { item.text = item.headline.map(AgentHeadline.pastTense) ?? "" }
                return item
            }
            if let headline = entry["headline"] as? String {
                steps.append(Item(kind: .tool, text: headline, status: .running, author: agent, headline: headline))
            }
            for step in steps { append(step, to: thread) }
            // Cards it's waiting on join its turn.
            for index in items.indices where items[index].author == agent && items[index].kind == .permission && items[index].status == .running {
                items[index].turn = thread.turn?.id
                thread.turnItems.append(items[index].id)
            }
            if entry["stopping"] as? Bool == true { thread.isStopping = true }
            thread.reasoning = entry["reasoning"] as? String
        }
    }
}
