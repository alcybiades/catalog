import Foundation
import AppKit
import CryptoKit

/// The app's one assistant: its conversations (each pinned to the model it
/// started with) and the model picker, shared by every window so a message
/// sent in one appears, streaming, in all of them. Each window attaches an
/// `AgentSession` for what stays its own: the open tab, the draft, and
/// where tools act. Chats are saved to `archive` and come back at launch.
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

    private struct WeakSession { weak var session: AgentSession? }

    init(archive: ChatArchive? = nil) {
        self.archive = archive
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
    /// since a CLI may read any open file. Sends are serialized on the main
    /// actor: once one starts, the conversation is responding and a second
    /// window's send is refused.
    func send(_ question: String, from session: AgentSession) {
        guard !current.isResponding else { return }
        attached.forEach { $0.prepareToSend?() }
        guard let context = session.contextProvider?() else { return }
        current.origin = session
        current.send(question, context: context)
    }

    func stop() { current.stop() }
    func stopAll() { conversations.forEach { $0.stop() } }

    /// Starts a fresh conversation with the selected model (reusing an empty one).
    func newConversation() {
        if current.items.isEmpty && current.backend == backend { return }
        if let empty = conversations.first(where: { $0.items.isEmpty }) {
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
    /// empty; otherwise it starts a new one (a CLI session can't switch).
    func choose(_ backend: AgentBackend) {
        self.backend = backend
        AgentBackend.preferred = backend
        if current.items.isEmpty {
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
    /// and most recent chat.
    func loadTranscripts(_ urls: [URL]) {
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
            conversation.loadTranscript(file)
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
    var draft = ""
    /// The panel on screen, which alone takes focus requests.
    @ObservationIgnored var activeStyle: AgentPanel.Style?
    /// Bumped to focus the input field.
    private(set) var focusRequest = 0
    /// Bumped to open the chat list (scripting).
    private(set) var chatListRequest = 0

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

    func requestFocus() { focusRequest += 1 }
    func requestChatList() { chatListRequest += 1 }

    func send(_ question: String) { store.send(question, from: self) }
    func stop() { store.stop() }
    func newConversation() { store.newConversation(); requestFocus() }
    func select(_ conversation: AgentConversation) { store.select(conversation); requestFocus() }
    func choose(_ backend: AgentBackend) { store.choose(backend); requestFocus() }
    func close(_ conversation: AgentConversation) { store.close(conversation) }
}

/// One conversation with one model. Claude Code and Codex keep their own
/// session (resumed by id each turn); the API backend keeps the history.
@MainActor @Observable
final class AgentConversation: Identifiable {
    struct Item: Identifiable, Equatable {
        enum Kind: String, Equatable { case user, assistant, tool, error }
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
    }

    /// Stable across launches: the chat's file name.
    let id: UUID
    /// Fixed once the conversation has messages.
    var backend: AgentBackend
    private(set) var items: [Item] = [] {
        didSet { itemsChanged() }
    }
    private(set) var isResponding = false
    /// When a message was last sent or received: the chat list's order.
    var lastActivity: Date
    /// Replies arrived while the chat wasn't on screen.
    var isUnread = false
    @ObservationIgnored weak var store: AgentStore?
    /// The window the latest message came from: its tab is the one the
    /// context described, and its tools open files there.
    @ObservationIgnored weak var origin: AgentSession?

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

    /// Scripting (test mode only): shows a canned exchange, as JSON
    /// `[{"role": "user"|"assistant"|"tool", "text", "detail"?, "url"?, "media"?: [path or URL]}]`
    /// (paths are relative to the JSON file; replies' own media references
    /// show too), without calling a model. The list may instead be the
    /// `"items"` of `{"minutesAgo"?: N, "unread"?: Bool, "responding"?: Bool}`
    /// to stage the chat list.
    func loadTranscript(_ url: URL) {
        guard AppState.isTesting, let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) else { return }
        let options = json as? [String: Any] ?? [:]
        guard let entries = json as? [[String: Any]] ?? options["items"] as? [[String: Any]] else { return }
        let kinds: [String: Item.Kind] = ["user": .user, "assistant": .assistant, "tool": .tool, "error": .error]
        let folder = url.deletingLastPathComponent()
        func resolve(_ path: String) -> URL {
            path.hasPrefix("http://") || path.hasPrefix("https://") ? URL(string: path)!
                : URL(fileURLWithPath: path, relativeTo: folder).absoluteURL
        }
        items = entries.compactMap { entry in
            guard let kind = (entry["role"] as? String).flatMap({ kinds[$0] }), let text = entry["text"] as? String else { return nil }
            var item = Item(kind: kind, text: text, detail: entry["detail"] as? String, url: (entry["url"] as? String).map(resolve))
            item.media = (entry["media"] as? [String] ?? []).compactMap { path in
                let target = resolve(path)
                return AgentMedia.from(target) ?? AgentMedia(url: target, kind: .image)
            }
            if kind == .assistant, item.media.isEmpty {
                item.media = AgentMediaParser.references(inText: text, directory: folder)
            }
            return item
        }
        if let minutes = options["minutesAgo"] as? Double { lastActivity = Date().addingTimeInterval(-minutes * 60) }
        if let unread = options["unread"] as? Bool { isUnread = unread }
        if options["responding"] as? Bool == true { isResponding = true }
    }

    var title: String {
        guard let first = items.first(where: { $0.kind == .user })?.text else { return "New Session" }
        let line = first.split(separator: "\n").first.map(String.init) ?? first
        return line.count > 48 ? String(line.prefix(48)) + "…" : line
    }

    /// The CLI's session, resumed on every later turn.
    @ObservationIgnored private var cliSessionID: String?
    @ObservationIgnored private var history: [[String: Any]] = []
    /// Digest of the text last sent per context, so unchanged articles and
    /// notes aren't resent every turn (they stay cached in the prefix).
    @ObservationIgnored private var sentDigests: [String: String] = [:]
    @ObservationIgnored private var sentImages: Set<String> = []
    @ObservationIgnored private var lastContextKey: String?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Where relative media paths in replies resolve.
    @ObservationIgnored private var mediaDirectory: URL?
    /// MCP servers already reported as needing sign-in here.
    @ObservationIgnored private var reportedServers: Set<String> = []

    func send(_ question: String, context: AgentContext) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isResponding else { return }
        let key = Self.key(for: context)
        lastActivity = Date()
        isUnread = false
        items.append(Item(kind: .user, text: question, detail: key == lastContextKey ? nil : context.label))
        lastContextKey = key
        isResponding = true
        mediaDirectory = context.workingDirectory
        let backend = backend

        task = Task { [weak self] in
            guard let self else { return }
            do {
                // The MCP servers enabled in Settings, tokens refreshed.
                let mcp = backend == .apple ? MCPLaunch.empty : await MCPStore.shared.launch()
                switch backend {
                case .claudeAPI:
                    guard let key = APIKeyStore.key else { throw AssistantError.needsSetup }
                    try await runClaude(apiKey: key, question: question, context: context, mcp: mcp)
                case .claudeCode(let model):
                    try await runCLI(question: question, context: context) { prompt, session, onEvent in
                        try await ClaudeCodeRunner.run(prompt: prompt, model: model, sessionID: session,
                                                       directory: context.workingDirectory,
                                                       extraDirectory: Self.extraDirectory(context), mcp: mcp, onEvent: onEvent)
                    }
                case .codex(let model):
                    let images = context.kind == .image ? [context.fileURL].compactMap { $0 } : []
                    try await runCLI(question: question, context: context) { prompt, session, onEvent in
                        try await CodexRunner.run(prompt: prompt, model: model, sessionID: session,
                                                  directory: context.workingDirectory,
                                                  extraDirectory: Self.extraDirectory(context),
                                                  images: images, mcp: mcp, onEvent: onEvent)
                    }
                case .apple:
                    if let reason = AppleAssistant.unavailableReason { throw AssistantError.appleUnavailable(reason) }
                    try await runApple(question: question, context: context)
                }
            } catch is CancellationError {
            } catch let error as URLError where error.code == .cancelled {
            } catch {
                items.append(Item(kind: .error, text: error.localizedDescription))
            }
            finish()
        }
    }

    func stop() {
        // A staged transcript (scripting) responds without a task.
        if task == nil, isResponding { isResponding = false }
        task?.cancel()
        task = nil
    }

    func reset() {
        stop()
        items.removeAll()
        history.removeAll()
        sentDigests.removeAll()
        sentImages.removeAll()
        lastContextKey = nil
        reportedServers.removeAll()
        cliSessionID = nil
        isResponding = false
    }

    private func finish() {
        for index in items.indices where items[index].status == .running {
            items[index].status = .failed
            items[index].detail = "Stopped"
        }
        // Media the replies mention, once their text is complete.
        for index in items.indices where items[index].kind == .assistant && items[index].media.isEmpty {
            items[index].media = AgentMediaParser.references(inText: items[index].text, directory: mediaDirectory)
        }
        // A cancelled tool round leaves tool_use blocks without results; the
        // API would reject the next turn, so close them out.
        if let last = history.last, last["role"] as? String == "assistant",
           let content = last["content"] as? [[String: Any]] {
            let pending = content.filter { $0["type"] as? String == "tool_use" }.compactMap { $0["id"] as? String }
            if !pending.isEmpty {
                history.append(["role": "user", "content": pending.map {
                    ["type": "tool_result", "tool_use_id": $0, "content": "Stopped by the user.", "is_error": true] as [String: Any]
                }])
            }
        }
        isResponding = false
        task = nil
        store?.save(self)
    }

    // MARK: Saving

    /// The chat as saved: a running step (cut off by quitting) reads as stopped.
    var record: ChatRecord {
        ChatRecord(id: id, backend: backend.storageValue, lastActivity: lastActivity, isUnread: isUnread,
                   items: items.map { item in
                       var status = item.status, detail = item.detail
                       if status == .running { status = .failed; detail = "Stopped" }
                       return ChatRecord.Item(id: item.id, kind: item.kind.rawValue, text: item.text, detail: detail,
                                              status: status.rawValue, url: item.url,
                                              media: item.media.isEmpty ? nil : item.media.map { ChatRecord.Media(url: $0.url, kind: $0.kind.rawValue) })
                   },
                   threads: [ChatRecord.genericThread: ChatRecord.Thread(cliSessionID: cliSessionID,
                                                                         history: history.isEmpty ? nil : history.map(JSONValue.init))])
    }

    /// A saved chat; nil when its model is unknown.
    convenience init?(record: ChatRecord) {
        guard let backend = AgentBackend(storageValue: record.backend) else { return nil }
        self.init(backend: backend, id: record.id, lastActivity: record.lastActivity)
        isUnread = record.isUnread
        items = record.items.compactMap { saved in
            guard let kind = Item.Kind(rawValue: saved.kind) else { return nil }
            var item = Item(id: saved.id, kind: kind, text: saved.text, detail: saved.detail,
                            status: Item.Status(rawValue: saved.status) ?? .done, url: saved.url,
                            media: (saved.media ?? []).compactMap { media in
                                AgentMedia.Kind(rawValue: media.kind).map { AgentMedia(url: media.url, kind: $0) }
                            })
            if item.status == .running {
                item.status = .failed
                item.detail = "Stopped"
            }
            return item
        }
        let thread = record.threads[ChatRecord.genericThread]
        cliSessionID = thread?.cliSessionID
        history = (thread?.history ?? []).compactMap { $0.any as? [String: Any] }
    }

    // MARK: Claude

    private func runClaude(apiKey: String, question: String, context: AgentContext, mcp: MCPLaunch) async throws {
        var content: [[String: Any]] = [["type": "text", "text": contextText(context)]]
        if context.kind == .image, let url = context.fileURL, !sentImages.contains(url.path),
           let image = NSImage(contentsOf: url), let jpeg = AgentImage.jpeg(image) {
            content.append(AgentImage.block(jpeg))
            sentImages.insert(url.path)
        }
        content.append(["type": "text", "text": question])
        history.append(["role": "user", "content": content])

        let tools = AgentTools(root: context.workingDirectory, openFile: context.fileURL) { [weak self] url in
            guard let self else { return }
            (self.origin ?? self.store?.frontmost)?.openFile?(url)
        }
        // The MCP connector: Anthropic calls remote servers' tools itself.
        let connector = mcp.messagesAPI()
        let names = mcp.displayNames
        var serverCalls: [String: UUID] = [:]
        for _ in 0..<40 {
            var textItems: [Int: UUID] = [:]
            var toolItems: [Int: UUID] = [:]
            let turn = try await ClaudeAgent.turn(apiKey: apiKey, messages: history, tools: AgentTools.definitions + connector.toolsets,
                                                  mcpServers: connector.servers) { event in
                switch event {
                case .blockStarted(let index, "text", _):
                    let item = Item(kind: .assistant, text: "")
                    textItems[index] = item.id
                    items.append(item)
                case .blockStarted(let index, "tool_use", let name):
                    let item = Item(kind: .tool, text: Self.pendingLabel(name ?? "tool"), status: .running)
                    toolItems[index] = item.id
                    items.append(item)
                case .textDelta(let index, let text):
                    if let id = textItems[index] { update(id) { $0.text += text } }
                case .serverBlock(_, let block):
                    if block["type"] as? String == "mcp_tool_use", let id = block["id"] as? String {
                        let server = block["server_name"] as? String ?? ""
                        let item = Item(kind: .tool, text: MCPToolLabel.label(server: names[server] ?? server, tool: block["name"] as? String ?? "",
                                                                              input: block["input"] as? [String: Any] ?? [:]), status: .running)
                        serverCalls[id] = item.id
                        items.append(item)
                    } else if let id = block["tool_use_id"] as? String, let itemID = serverCalls[id] {
                        let failed = block["is_error"] as? Bool == true
                        let media = failed ? [] : AgentMediaParser.references(inToolResult: block["content"], directory: context.workingDirectory,
                                                                               cache: AgentMediaLoader.directory)
                        update(itemID) {
                            $0.status = failed ? .failed : .done
                            $0.text = Self.pastTense($0.text)
                            $0.media = media
                        }
                    }
                default:
                    break
                }
            }
            // Empty text items (a block that never got text) disappear.
            items.removeAll { $0.kind == .assistant && $0.text.isEmpty && textItems.values.contains($0.id) }

            history.append(["role": "assistant", "content": turn.content.map {
                var block = $0
                block[ClaudeAgent.invalidInputKey] = nil
                return block
            }])

            switch turn.stopReason {
            case "tool_use":
                break
            case "pause_turn":
                // A long server-side (MCP) turn paused: send it back to continue.
                continue
            case "refusal":
                throw AssistantError.refused
            case "max_tokens" where turn.content.contains(where: { $0["type"] as? String == "tool_use" }):
                throw AssistantError.api("The response was cut off before a file change finished. Try asking for a smaller change.")
            default:
                return
            }

            var results: [[String: Any]] = []
            let calls = turn.content.filter { $0["type"] as? String == "tool_use" }
            let itemIDs = toolItems.keys.sorted().compactMap { toolItems[$0] }
            for (offset, call) in calls.enumerated() {
                try Task.checkCancellation()
                let id = call["id"] as? String ?? ""
                let name = call["name"] as? String ?? ""
                let input = call["input"] as? [String: Any] ?? [:]
                let itemID = offset < itemIDs.count ? itemIDs[offset] : nil
                if let itemID { update(itemID) { $0.text = AgentTools.describe(name, input) } }
                let outcome: ToolOutcome
                if let raw = call[ClaudeAgent.invalidInputKey] as? String {
                    outcome = .failure("The tool input was not valid JSON, so nothing ran. Received: \(raw.prefix(2000))",
                                       summary: "Invalid tool input")
                } else {
                    outcome = await tools.run(name, input: input)
                }
                if let itemID {
                    update(itemID) {
                        $0.text = outcome.summary
                        $0.status = outcome.isError ? .failed : .done
                        $0.url = outcome.url
                    }
                }
                var result: [String: Any] = ["type": "tool_result", "tool_use_id": id, "content": outcome.content]
                if outcome.isError { result["is_error"] = true }
                results.append(result)
            }
            history.append(["role": "user", "content": results])
        }
        throw AssistantError.api("Stopped after many steps. Ask again to continue.")
    }

    private static func pendingLabel(_ name: String) -> String {
        AgentTools.describe(name, [:]).replacingOccurrences(of: " .", with: "…")
    }

    /// The per-turn context block, plus the article or note text when it is
    /// new to the conversation or has changed since it was last sent.
    private func contextText(_ context: AgentContext) -> String {
        let tools = AgentTools(root: context.workingDirectory, openFile: nil) { _ in }
        var lines = ["<context>", "Working directory: \(context.workingDirectory.path)"]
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
        case .home, .other:
            lines.append("Open tab: \(context.title) (nothing is open)")
        }
        lines.append("</context>")
        var text = lines.joined(separator: "\n")
        if let body = context.text, !body.isEmpty {
            let key = Self.key(for: context)
            let digest = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
            if sentDigests[key] != digest {
                sentDigests[key] = digest
                switch context.kind {
                case .article:
                    text += "\n\n<article title=\"\(context.title)\">\n\(body)\n</article>"
                default:
                    text += "\n\n<note title=\"\(context.title)\">\n\(body)\n</note>"
                }
            } else {
                text += "\n(The open tab's text is unchanged since you last saw it.)"
            }
        }
        return text
    }

    private static func key(for context: AgentContext) -> String {
        context.fileURL?.path ?? context.articleURL?.absoluteString ?? "\(context.kind)-\(context.title)"
    }

    // MARK: Claude Code and Codex

    /// The open file's folder, when it lies outside the working directory.
    private static func extraDirectory(_ context: AgentContext) -> URL? {
        guard let file = context.fileURL, context.kind == .note || context.kind == .image else { return nil }
        let folder = file.deletingLastPathComponent().standardizedFileURL
        return folder.path.hasPrefix(context.workingDirectory.standardizedFileURL.path) ? nil : folder
    }

    /// Resumes the CLI's session; when the CLI no longer has it (a chat
    /// from an earlier launch, or another folder), starts a fresh one.
    private func runCLI(question: String, context: AgentContext,
                        run: (String, String?, @MainActor (AgentStreamEvent) -> Void) async throws -> Void) async throws {
        try FileManager.default.createDirectory(at: context.workingDirectory, withIntermediateDirectories: true)
        let resuming = cliSessionID != nil
        let count = items.count
        do {
            try await runCLITurn(question: question, context: context, run: run)
        } catch AssistantError.api(let message) where resuming && AgentCLISession.isMissing(message) && items.count == count {
            cliSessionID = nil
            sentDigests.removeAll()
            try await runCLITurn(question: question, context: context, run: run)
        }
    }

    private func runCLITurn(question: String, context: AgentContext,
                            run: (String, String?, @MainActor (AgentStreamEvent) -> Void) async throws -> Void) async throws {
        let prompt = cliContextText(context) + "\n\n" + question
        var textItems: [String: UUID] = [:]
        var toolItems: [String: UUID] = [:]
        var failure: String?
        try await run(prompt, cliSessionID) { [weak self] event in
            guard let self else { return }
            switch event {
            case .session(let id):
                cliSessionID = id
            case .text(let key, let delta):
                if let id = textItems[key] {
                    update(id) { $0.text += delta }
                } else {
                    let item = Item(kind: .assistant, text: delta)
                    textItems[key] = item.id
                    items.append(item)
                }
            case .fullText(let key, let text):
                if let id = textItems[key] {
                    update(id) { $0.text = text }
                } else {
                    let item = Item(kind: .assistant, text: text)
                    textItems[key] = item.id
                    items.append(item)
                }
            case .toolStarted(let key, let label):
                guard toolItems[key] == nil else { return }
                let item = Item(kind: .tool, text: label, status: .running)
                toolItems[key] = item.id
                items.append(item)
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
                    guard let name = MCPStore.shared.displayName(forKey: key), reportedServers.insert(key).inserted else { continue }
                    items.append(Item(kind: .error, text: state == "needs-auth"
                        ? "\(name) needs you to sign in. Choose Sign In beside it in Settings (⌘,) → integrations."
                        : "\(name) couldn’t connect. Check it in Settings (⌘,) → integrations."))
                }
            case .willModify(let url):
                NotificationCenter.default.post(name: .agentWillModifyFile, object: nil, userInfo: ["url": url])
            case .failure(let message):
                failure = message
            }
        }
        NotificationCenter.default.post(name: .agentDidModifyFiles, object: nil, userInfo: [:])
        if let failure { throw AssistantError.api(failure) }
    }

    private static func pastTense(_ label: String) -> String {
        for (present, past) in [("Reading ", "Read "), ("Writing ", "Wrote "), ("Editing ", "Edited "), ("Running ", "Ran "),
                                ("Finding ", "Found "), ("Searching ", "Searched "), ("Fetching ", "Fetched "),
                                ("Updating ", "Updated "), ("Using ", "Used "), ("Loading ", "Loaded ")] where label.hasPrefix(present) {
            return past + label.dropFirst(present.count)
        }
        return label
    }

    /// The context block for a CLI turn. The CLIs read notes and images
    /// themselves; article text is included when new or changed.
    private func cliContextText(_ context: AgentContext) -> String {
        var lines = ["<context>", "Working directory: \(context.workingDirectory.path)"]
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
        case .home, .other:
            lines.append("Open tab: \(context.title) (nothing is open)")
        }
        if backend.isCodex && cliSessionID == nil {
            lines.append("")
            lines.append(AgentCLIPrompt.instructions)
        }
        lines.append("</context>")
        var text = lines.joined(separator: "\n")
        let body = context.kind == .article || (context.kind == .note && context.fileURL == nil) ? context.text : nil
        if let body, !body.isEmpty {
            let key = Self.key(for: context)
            let digest = SHA256.hash(data: Data(body.utf8)).map { String(format: "%02x", $0) }.joined()
            if sentDigests[key] != digest {
                sentDigests[key] = digest
                text += "\n\n<\(context.kind == .article ? "article" : "note") title=\"\(context.title)\">\n\(body)\n</\(context.kind == .article ? "article" : "note")>"
            }
        }
        return text
    }

    // MARK: Apple Intelligence

    private func runApple(question: String, context: AgentContext) async throws {
        let turns = items.dropLast().compactMap { item -> ChatTurn? in
            switch item.kind {
            case .user: return ChatTurn(role: .user, text: item.text)
            case .assistant: return ChatTurn(role: .assistant, text: item.text)
            default: return nil
            }
        }
        let reply = Item(kind: .assistant, text: "")
        items.append(reply)
        let source = (context.text ?? "") .isEmpty ? "The reader has \(context.title) open." : context.text!
        for try await text in AppleAssistant.stream(context: source, history: Array(turns), question: question) {
            update(reply.id) { $0.text = text }
        }
        items.removeAll { $0.id == reply.id && $0.text.isEmpty }
    }

    private func update(_ id: UUID, _ change: (inout Item) -> Void) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[index])
    }
}
