import Foundation
import Testing
import UIKit
import CatalogCore
@testable import CatalogiOS

/// Group chats and handoffs (the Mac's routing rules), approval cards,
/// interruption and resume, and retries, driven through `ChatSession` with
/// scripted transports (no network).
@MainActor @Suite struct AgentChatTests {
    let root: URL
    let store: ChatStore
    let roster: [AgentProfile]

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("chat-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = Fixtures.makeFolder(in: base)
        store = ChatStore(archive: ChatArchive(directory: base.appendingPathComponent("Chats")),
                          permissions: PermissionStore(directory: base.appendingPathComponent("Permissions")))
        roster = AgentProfiles.load(workspace: root)
    }

    var lorekeeper: AgentProfile { roster.first { $0.name == "Lorekeeper" }! }
    var storyboard: AgentProfile { roster.first { $0.name == "Storyboard" }! }

    func context(_ transport: AgentTransport) -> ChatTurnContext {
        ChatTurnContext(transport: transport, scope: FileScope(root: root), roster: roster, permissions: store.permissions)
    }

    func settle(_ session: ChatSession, until condition: () -> Bool = { false }) async throws {
        for _ in 0..<400 {
            if condition() { return }
            if !session.isResponding && !condition() {
                try await Task.sleep(for: .milliseconds(30))
                if !session.isResponding { return }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Routing and handoffs

    @Test func handoffGoesToTheMentionedAgentAndComesBack() async throws {
        // The fixture folder has the staged chat's outline; this run writes it afresh.
        try FileManager.default.removeItem(at: root.appendingPathComponent("Projects/Kyoto Clip.md"))
        let transport = ScriptedTransport(wordDelay: .zero, script: ScriptedTransport.demoRouter.script!)
        let session = store.newChat(agents: [lorekeeper, storyboard], workspace: root, model: ClaudeModel.opus.id)
        session.send("@Lorekeeper can we get a short video of the Kyoto plan?", context: context(transport))
        try await settle(session)

        let requests = transport.log.requests
        #expect(requests.map(\.agentName) == ["Lorekeeper", "Storyboard", "Lorekeeper"])
        // Only the mentioned agent answers the user; Storyboard wakes on Lorekeeper's mention.
        #expect(requests[0].prompt.contains("The user wrote to you."))
        #expect(requests[1].prompt.contains("User: @Lorekeeper can we get a short video"))
        #expect(requests[1].prompt.contains("Lorekeeper: I'll gather the Kyoto notes."))
        #expect(requests[1].prompt.hasSuffix("@Lorekeeper mentioned you."))
        // The result comes back to Lorekeeper, with Storyboard's reply.
        #expect(requests[2].prompt.contains("Storyboard: Outlined a four-shot"))
        #expect(requests[2].prompt.hasSuffix("@Storyboard mentioned you."))
        #expect(requests[1].agentFolder == "agent-memories/Storyboard")
        #expect(requests[1].model == "claude-sonnet-5-5")     // Storyboard's own model
        #expect(requests[0].model == ClaudeModel.opus.id)
        #expect(requests[1].systemPrompt.contains("This chat's participants are the user, you, and Lorekeeper."))

        let replies = session.items.filter { $0.kind == .assistant }
        #expect(replies.map(\.author) == [lorekeeper.id, storyboard.id, lorekeeper.id])
        #expect(replies.map(\.seq) == [1, 2, 3])
        let tool = session.items.first { $0.kind == .tool }
        #expect(tool?.author == storyboard.id)
        #expect(tool?.change?.kind == .created)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Projects/Kyoto Clip.md").path))

        // Saved with per-agent threads, cursors and the shared log.
        let record = session.record
        #expect(record.participants == [lorekeeper.id, storyboard.id])
        #expect(record.threads[lorekeeper.id.uuidString]?.cursor == 3)
        #expect(record.threads[storyboard.id.uuidString]?.history?.isEmpty == false)
        let restored = ChatSession(record: record)
        #expect(restored.items.map(\.seq) == session.items.map(\.seq))
        #expect(restored.thread(for: storyboard.id).cursor == session.thread(for: storyboard.id).cursor)
    }

    @Test func messageWithoutMentionGoesToEveryoneAndPassIsHidden() async throws {
        let transport = ScriptedTransport(wordDelay: .zero) { request in
            request.agentName == "Storyboard" ? [.text("[[pass]]")] : [.text("Here's the summary.")]
        }
        let session = store.newChat(agents: [lorekeeper, storyboard], workspace: root, model: ClaudeModel.opus.id)
        session.send("Summarize the reading list", context: context(transport))
        try await settle(session)
        #expect(Set(transport.log.requests.compactMap(\.agentName)) == ["Lorekeeper", "Storyboard"])
        #expect(transport.log.requests.allSatisfy { $0.prompt.hasSuffix("The user wrote to everyone in the chat.") })
        #expect(session.visibleItems.filter { $0.kind == .assistant }.map(\.text) == ["Here's the summary."])
    }

    @Test func hopBudgetStopsAgentsPingingForever() async throws {
        let transport = ScriptedTransport(wordDelay: .zero) { request in
            [.text(request.agentName == "Lorekeeper" ? "@Storyboard your turn." : "@Lorekeeper back to you.")]
        }
        let session = store.newChat(agents: [lorekeeper, storyboard], workspace: root, model: ClaudeModel.opus.id)
        session.send("@Lorekeeper start", context: context(transport))
        try await settle(session)
        // One turn for the user's message, then at most 8 agent-triggered ones.
        #expect(transport.log.requests.count == 1 + ChatSession.hopBudget)
        // A pending ping waits for the user's next message, which resets the budget.
        #expect(session.thread(for: storyboard.id).inbox.isEmpty == false || session.thread(for: lorekeeper.id).inbox.isEmpty == false)
    }

    @Test func userInterruptsARunningAgent() async throws {
        let slow = ScriptedTransport(steps: [.text(String(repeating: "word ", count: 200))], wordDelay: .milliseconds(20))
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("Tell me everything", context: context(slow))
        try await Task.sleep(for: .milliseconds(150))
        #expect(session.isResponding)
        session.send("Actually, stop and summarize", context: context(slow))
        try await Task.sleep(for: .milliseconds(150))
        let requests = slow.log.requests
        #expect(requests.count == 2)
        #expect(requests[1].prompt.contains("The user interrupted your previous reply."))
        session.stop()
        try await settle(session)
        // The cut-off reply is numbered before the message that cut it off.
        let first = session.items.first { $0.kind == .assistant }
        let second = session.items.filter { $0.kind == .user }[1]
        #expect((first?.seq ?? 99) < (second.seq ?? 0))
    }

    @Test func mentionsMatchLongestNameAndSkipEmails() {
        let a = UUID(), b = UUID()
        let agents = [(id: a, name: "Krea"), (id: b, name: "Krea Bots")]
        #expect(AgentMentions.mentioned(in: "@Krea Bots make a video, then @krea check", among: agents) == [b, a])
        #expect(AgentMentions.mentioned(in: "mail me at x@Krea.com", among: agents).isEmpty)
        #expect(AgentMentions.completing("ask @Kr", with: "Krea Bots") == "ask @Krea Bots ")
        #expect(ChatLog.numbers(for: [("user", nil), ("assistant", a), ("tool", a), ("assistant", a), ("assistant", b), ("user", nil)])
                == [0, 1, nil, 1, 2, 3])
    }

    // MARK: Permissions

    @Test func deleteAsksAndRespectsDenyWithNote() async throws {
        let transport = ScriptedTransport(wordDelay: .zero, script: ScriptedTransport.demoRouter.script!)
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("Please tidy the folder", context: context(transport))
        try await settle(session) { session.awaitingApproval }
        let card = try #require(session.items.first { $0.kind == .permission })
        #expect(card.permission?.subject == "Budget.csv")
        #expect(card.permission?.suggestion == nil)       // never "always" for the folder's top level
        #expect(card.author == lorekeeper.id)
        #expect(session.isResponding)                      // the turn waits for the answer
        session.resolvePermission(card.id, .deny(note: "I still need it"))
        try await settle(session)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Budget.csv").path))
        #expect(session.items.first { $0.id == card.id }?.detail == "Denied · “I still need it”")
        #expect(session.items.contains { $0.kind == .tool && $0.status == .failed && $0.text.hasPrefix("Declined") })
        #expect(session.items.last { $0.kind == .assistant }?.text == "Okay, I left **Budget.csv** where it is.")
        // The model was told, with the note.
        let history = session.thread(for: lorekeeper.id).history
        #expect(history.isEmpty == false)
    }

    @Test func alwaysAllowIsRememberedForThatAgentInThatFolder() async throws {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Old"), withIntermediateDirectories: true)
        for name in ["a.md", "b.md"] { try "x".write(to: root.appendingPathComponent("Old/\(name)"), atomically: true, encoding: .utf8) }
        let transport = ScriptedTransport(wordDelay: .zero) { request in
            let path = request.prompt.contains("first") ? "Old/a.md" : "Old/b.md"
            return [.tool("delete_file", #"{"path": "\#(path)"}"#), .text("Deleted.")]
        }
        let session = store.newChat(agents: [], workspace: root, model: ClaudeModel.opus.id)
        session.send("delete the first", context: context(transport))
        try await settle(session) { session.awaitingApproval }
        let card = try #require(session.items.first { $0.kind == .permission })
        let rule = try #require(card.permission?.suggestion)
        #expect(rule == PermissionRule(kind: .folder, value: "Old", write: true))
        session.resolvePermission(card.id, .always(rule))
        try await settle(session)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Old/a.md").path))
        #expect(store.permissions.rules(folder: root, agent: nil) == [rule])
        // Same folder, no card this time; another agent would still be asked.
        session.send("delete the second", context: context(transport))
        try await settle(session)
        #expect(session.items.filter { $0.kind == .permission }.count == 1)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Old/b.md").path))
        #expect(store.permissions.rules(folder: root, agent: lorekeeper.id).isEmpty)
    }

    @Test func stoppingAnswersAWaitingCard() async throws {
        let transport = ScriptedTransport(wordDelay: .zero, script: ScriptedTransport.demoRouter.script!)
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("tidy up", context: context(transport))
        try await settle(session) { session.awaitingApproval }
        session.stop()
        try await settle(session)
        #expect(!session.isResponding)
        #expect(session.items.first { $0.kind == .permission }?.detail == "Stopped")
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Budget.csv").path))
    }

    // MARK: Interruption and resume

    @Test func suspendedTurnKeepsItsPartialReplyAndContinues() async throws {
        let transport = ScriptedTransport(wordDelay: .milliseconds(15)) { request in
            request.prompt.contains(AgentTurnPrompt.continueNote) ? [.text("…and that's the rest.")]
                : [.text(String(repeating: "part ", count: 200))]
        }
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("Write a long answer", context: context(transport))
        try await Task.sleep(for: .milliseconds(200))
        store.enteredBackground()
        store.suspendRunningTurns()      // the background task's time ran out
        try await settle(session)
        let thread = session.thread(for: lorekeeper.id)
        #expect(thread.lifecycle.canContinue)
        let partial = try #require(session.items.first { $0.kind == .assistant })
        #expect(partial.text.hasPrefix("part part"))
        #expect(partial.seq != nil)
        #expect(!session.items.contains { $0.kind == .error })

        // Saved and restored (the app may be killed while suspended): still continuable.
        let restored = ChatSession(record: session.record)
        #expect(restored.thread(for: lorekeeper.id).lifecycle.canContinue)

        store.enteredForeground()
        session.continueTurn(thread, context: context(transport))
        try await settle(session)
        #expect(!thread.lifecycle.canContinue)
        #expect(transport.log.requests.last?.prompt.contains(AgentTurnPrompt.continueNote) == true)
        #expect(session.items.last { $0.kind == .assistant }?.text == "…and that's the rest.")
    }

    @Test func connectionLostInBackgroundIsASuspensionNotAnError() async throws {
        let transport = ScriptedTransport(steps: [.text("Working on it"), .fail(.api("unused"))], wordDelay: .milliseconds(5))
        let failing = FailingTransport(inner: transport, error: URLError(.networkConnectionLost))
        let session = store.newChat(agents: [], workspace: root, model: ClaudeModel.opus.id)
        session.send("Go", context: context(failing))
        store.enteredBackground()
        try await settle(session)
        #expect(session.generic.lifecycle.canContinue)
        #expect(!session.items.contains { $0.kind == .error })
    }

    @Test func overloadOffersRetryWhichRollsBackHistory() async throws {
        let counter = Counter()
        let transport = ScriptedTransport(wordDelay: .zero) { _ in
            counter.next() == 0 ? [.fail(.overloaded)] : [.text("Here you go.")]
        }
        let session = store.newChat(agents: [], workspace: root, model: ClaudeModel.opus.id)
        session.send("Hello", context: context(transport))
        try await settle(session)
        let error = try #require(session.items.first { $0.kind == .error })
        #expect(error.text == AgentError.overloaded.localizedDescription)
        #expect(error.retryThread == ChatRecord.genericThread)
        session.retry(error, context: context(transport))
        try await settle(session)
        #expect(!session.items.contains { $0.kind == .error })
        #expect(session.items.last?.text == "Here you go.")
        // The retry started from the same history (no doubled user message).
        let second = transport.log.requests[1]
        #expect(second.history.isEmpty)
        #expect(second.prompt == "Hello")
    }

    @Test func missingKeyErrorOffersSettings() async throws {
        let transport = ScriptedTransport(steps: [.fail(.needsKey)], wordDelay: .zero)
        let session = store.newChat(agents: [], workspace: root, model: ClaudeModel.opus.id)
        session.send("Hi", context: context(transport))
        try await settle(session)
        let error = try #require(session.items.first { $0.kind == .error })
        #expect(error.needsKey)
        #expect(error.retryThread == nil)
    }

    // MARK: Attachments and undo

    @Test func attachmentsReachTheTurnOnce() async throws {
        let photo = try store.storeAttachment(Fixtures.image(size: CGSize(width: 3000, height: 2000), hue: 0.3).pngData()!, name: "p.png")
        let transport = ScriptedTransport(steps: [.text("Nice.")], wordDelay: .zero)
        let session = store.newChat(agents: [], workspace: root, model: ClaudeModel.opus.id)
        let attachments = [ChatAttachment(url: photo, kind: .image),
                           ChatAttachment(url: root.appendingPathComponent("Welcome.md"), kind: .document, folderPath: "Welcome.md")]
        session.send("What's this?", attachments: attachments, context: context(transport))
        try await settle(session)
        let first = transport.log.requests[0]
        // The photo as a downscaled JPEG; the folder file by path, for the tools.
        guard case .image(_, let jpeg)? = first.attachments.first else { Issue.record("no image"); return }
        #expect(first.attachments.count == 1)
        let size = UIImage(data: jpeg)!.size
        #expect(max(size.width, size.height) <= 1568)
        #expect(first.prompt == "What's this?\n(Attached: p.png, Welcome.md)")
        session.send("And now?", context: context(transport))
        try await settle(session)
        #expect(transport.log.requests[1].attachments.isEmpty)
        let record = session.record
        #expect(record.items[0].media?.count == 2)
        #expect(ChatSession(record: record).items[0].attachments.last?.folderPath == "Welcome.md")
    }

    @Test func editChipUndoesThatEdit() async throws {
        let transport = ScriptedTransport(steps: [
            .tool("edit_file", #"{"path": "Projects/Kyoto Trip.md", "old_text": "- [ ] Rail pass", "new_text": "- [x] Rail pass"}"#),
            .text("Ticked it."),
        ], wordDelay: .zero)
        let session = store.newChat(agents: [], workspace: root, model: ClaudeModel.opus.id)
        let url = root.appendingPathComponent("Projects/Kyoto Trip.md")
        let before = try String(contentsOf: url, encoding: .utf8)
        session.send("Tick the rail pass", context: context(transport))
        try await settle(session)
        let tool = try #require(session.items.first { $0.kind == .tool })
        let change = try #require(tool.change)
        #expect(change.summary == "Edited Projects/Kyoto Trip.md · +1 −1")
        #expect(change.diff().contains { $0.kind == .added && $0.text == "- [x] Rail pass" })
        try session.undoChange(of: tool.id, scope: FileScope(root: root))
        #expect(try String(contentsOf: url, encoding: .utf8) == before)
        #expect(session.items.first { $0.id == tool.id }?.change?.undone == true)
    }

    // MARK: Profiles from the phone

    @Test func agentMadeOnThePhoneJoinsChats() async throws {
        let profile = try await store.createAgent(name: "Krea Bots", instructions: "You make short videos.", tagline: nil, avatar: nil,
                                                  model: ClaudeModel.haiku.id, in: root)
        #expect(store.agents.contains { $0.id == profile.id })
        let session = store.newChat(agents: [profile], workspace: root, model: ClaudeModel.opus.id)
        #expect(session.model == ClaudeModel.haiku.id)
        try await store.deleteAgent(profile, in: root)
        #expect(!store.agents.contains { $0.id == profile.id })
        #expect(session.title(roster: store.agents) == "Removed agent")
    }
}

/// Fails with `error` after the inner transport's first event.
struct FailingTransport: AgentTransport {
    let inner: ScriptedTransport
    let error: Error & Sendable

    func run(_ request: AgentTurnRequest) -> AsyncThrowingStream<AgentEvent, Error> {
        let stream = inner.run(request)
        let error = error
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    for try await event in stream {
                        continuation.yield(event)
                        if case .text = event { break }
                    }
                } catch {}
                continuation.finish(throwing: error)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}
