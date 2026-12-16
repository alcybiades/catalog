import Foundation
import Testing
import CatalogCore
@testable import CatalogiOS

/// The quiet chat's pure rules (CatalogCore `QuietChat.swift`): headlines,
/// the narration rule, hold timings, the crowd line, transcript layout and
/// work summaries.
@Suite struct QuietChatCoreTests {
    // MARK: Headlines

    @Test func headlinesArePlainPresentParticiples() {
        func label(_ tool: String, _ input: [String: Any] = [:]) -> String? {
            ActivityHeadline.label(tool: tool, input: input)
        }
        #expect(label("read_file", ["path": "Lore/Hero.md"]) == "Reading Hero.md…")
        #expect(label("read_file") == "Reading a file…")
        #expect(label("Read", ["file_path": "/Users/x/notes/Hero.md"]) == "Reading Hero.md…")
        #expect(label("edit_file", ["path": "Notes.md"]) == "Editing Notes.md…")
        #expect(label("write_file", ["path": "a/b/New.md"]) == "Writing New.md…")
        #expect(label("search_files", ["query": "x"]) == "Searching the workspace…")
        #expect(ActivityHeadline.label(tool: "search_files", input: [:], place: "folder") == "Searching the folder…")
        #expect(label("list_directory", ["path": "."]) == "Looking through the workspace…")
        #expect(label("list_directory", ["path": "Projects"]) == "Looking in Projects…")
        #expect(label("move_file", ["from": "a/x.md", "to": "a/y.md"]) == "Renaming x.md…")
        #expect(label("move_file", ["from": "a/x.md", "to": "b/x.md"]) == "Moving x.md…")
        #expect(label("delete_file", ["path": "Budget.csv"]) == "Deleting Budget.csv…")
        #expect(label("tables_edit", ["path": "Reading List.md"]) == "Editing a table in Reading List.md…")
        // Commands: the model's own description, else a plain line; never the command.
        #expect(label("Bash", ["command": "swift test", "description": "Run tests"]) == "Running tests…")
        #expect(label("Bash", ["command": "ls -la", "description": "List files in current directory."]) == "Listing files in current directory…")
        #expect(label("Bash", ["command": "make"]) == "Running a command…")
        #expect(label("WebSearch", ["query": "kyoto"]) == "Searching the web…")
        #expect(label("WebFetch", ["url": "https://www.example.com/a/b?c=1"]) == "Reading example.com…")
        #expect(label("editor_view") == "Looking at the timeline…")
        #expect(label("editor_apply") == "Editing the timeline…")
        #expect(label("read_wikipedia_article", ["title": "Kyoto"]) == "Reading “Kyoto” on Wikipedia…")
        #expect(label("mcp__linear__create_issue") == "Linear · Create issue…")
        #expect(label("fetch_weather_report") == "Fetch weather report…")
        // Thinking is not a headline.
        #expect(label("TodoWrite") == nil)
    }

    @Test func commandDescriptionsBecomeParticiples() {
        func label(_ description: String) -> String? { ActivityHeadline.label(tool: "Bash", input: ["description": description]) }
        #expect(label("Run the build") == "Running the build…")
        #expect(label("make the archive") == "Making the archive…")
        #expect(label("Open the log") == "Opening the log…")
        #expect(label("Fix permissions") == "Fixing permissions…")
        #expect(label("Tie up loose ends") == "Tying up loose ends…")
        #expect(label("See what changed") == "Seeing what changed…")
        #expect(label("Checking status") == "Checking status…")
    }

    @Test func spokenForm() {
        #expect(ActivityHeadline.spoken(name: "Lorekeeper", headline: "Reading Hero.md…") == "Lorekeeper is reading Hero.md")
        #expect(ActivityHeadline.spoken(name: "Lorekeeper", headline: nil) == "Lorekeeper is working")
        #expect(ActivityHeadline.spoken(name: "Scout", headline: "Linear · Create issue…") == "Scout is working: Linear · Create issue")
    }

    // MARK: Narration

    @Test func shortTextBeforeAToolIsANote() {
        #expect(NarrationRule.decide(length: 30, age: 0.2, toolFollows: true, turnEnded: false) == .note)
        #expect(NarrationRule.decide(length: 30, age: 0.2, toolFollows: false, turnEnded: false) == .holding)
        #expect(NarrationRule.decide(length: 30, age: 1.0, toolFollows: false, turnEnded: false) == .message)
        #expect(NarrationRule.decide(length: 200, age: 0, toolFollows: true, turnEnded: false) == .message)
        #expect(NarrationRule.decide(length: 30, age: 0.1, toolFollows: false, turnEnded: true) == .message)
    }

    // MARK: Timing

    @Test func headlinesAreHeld() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var hold = HeadlineHold(now: t0)
        let immediate = hold.propose("Reading A…", at: t0)           // dots → text: at once
        #expect(immediate == nil)
        #expect(hold.shown == "Reading A…")
        let retry = hold.propose("Reading B…", at: t0.addingTimeInterval(0.3))
        #expect(retry == t0.addingTimeInterval(HeadlineHold.minimum))
        #expect(hold.shown == "Reading A…")
        let early = hold.tick(at: t0.addingTimeInterval(0.5))        // still too soon
        let due = hold.tick(at: t0.addingTimeInterval(0.81))
        #expect(early != nil && due == nil)
        #expect(hold.shown == "Reading B…")
        hold.refine("Reading B.md…")                                 // same step, more precise: in place
        #expect(hold.shown == "Reading B.md…" && hold.shownAt == t0.addingTimeInterval(0.81))
        hold.propose(nil, at: t0.addingTimeInterval(0.9))           // back to dots: at once
        #expect(hold.shown == nil)
    }

    @Test func crowdFollowsTheLatestChangeHeldThreeSeconds() {
        let t0 = Date(timeIntervalSince1970: 1000)
        func c(_ id: String, _ text: String?, _ at: Double) -> CrowdLine.Candidate {
            .init(id: id, name: id, headline: text, changed: t0.addingTimeInterval(at))
        }
        #expect(!CrowdLine.collapses(2) && CrowdLine.collapses(3))
        #expect(CrowdLine.title(3) == "3 agents are working…")
        var crowd = CrowdLine()
        crowd.update([c("A", "Reading…", 0), c("B", nil, 0), c("C", nil, 0)], at: t0)
        #expect(crowd.shown?.id == "A")
        let later = crowd.update([c("A", "Reading…", 0), c("B", "Writing…", 1), c("C", nil, 0)], at: t0.addingTimeInterval(1))
        #expect(crowd.shown?.id == "A" && later == t0.addingTimeInterval(3))
        crowd.update([c("A", "Reading…", 0), c("B", "Writing…", 1), c("C", nil, 0)], at: t0.addingTimeInterval(3))
        #expect(crowd.shown?.line == "B: Writing…")
        // Whoever is shown stops working: replaced at once.
        crowd.update([c("A", "Reading…", 0), c("C", nil, 0), c("D", nil, 0)], at: t0.addingTimeInterval(3.5))
        #expect(crowd.shown?.id == "A")
    }

    @Test func announcementsAreThrottled() {
        let t0 = Date(timeIntervalSince1970: 1000)
        var throttle = AnnouncementThrottle()
        let first = throttle.shouldAnnounce("A", at: t0)
        let tooSoon = throttle.shouldAnnounce("B", at: t0.addingTimeInterval(4))
        let unchanged = throttle.shouldAnnounce("A", at: t0.addingTimeInterval(20))
        let later = throttle.shouldAnnounce("C", at: t0.addingTimeInterval(11))
        #expect(first && !tooSoon && !unchanged && later)
    }

    // MARK: Transcript

    @Test func onlyMessagesShowAndWorkAttachesToTheTurnsLastMessage() {
        let agent = UUID(), turn = UUID(), user = UUID()
        let s1 = UUID(), n1 = UUID(), m1 = UUID(), s2 = UUID(), m2 = UUID()
        let entries: [QuietTranscript.Entry] = [
            .init(id: user, kind: .user, author: nil, seq: 0),
            .init(id: s1, kind: .step, author: agent, turn: turn),
            .init(id: n1, kind: .note, author: agent, turn: turn),
            .init(id: m1, kind: .message, author: agent, turn: turn, seq: 1),
            .init(id: s2, kind: .step, author: agent, turn: turn),
            .init(id: m2, kind: .message, author: agent, turn: turn, seq: 1),
        ]
        let layout = QuietTranscript.layout(entries)
        #expect(layout.rows == [user, m1, m2])
        #expect(layout.work == [m2: [s1, n1, s2]])
        // While the turn runs, its work stays with the status indicator.
        #expect(QuietTranscript.layout(entries, live: [turn]).work.isEmpty)
    }

    @Test func plainAnswersCarryNoWork() {
        let agent = UUID(), m = UUID()
        let layout = QuietTranscript.layout([.init(id: m, kind: .message, author: agent, turn: UUID())])
        #expect(layout.rows == [m] && layout.work.isEmpty)
    }

    @Test func aTurnThatSaidNothingLendsItsWorkToTheNextMessage() {
        let agent = UUID(), other = UUID()
        let s1 = UUID(), card = UUID(), m = UUID(), s2 = UUID(), om = UUID()
        let layout = QuietTranscript.layout([
            .init(id: s1, kind: .step, author: agent, turn: UUID()),
            .init(id: card, kind: .permission, author: agent),
            .init(id: om, kind: .message, author: other, turn: UUID()),
            .init(id: m, kind: .message, author: agent, turn: UUID()),
            .init(id: s2, kind: .step, author: agent, turn: UUID()),   // trailing, said nothing: to the one before
        ])
        #expect(layout.rows == [card, om, m])
        #expect(layout.work == [m: [s1, s2]])
    }

    @Test func oldChatsWithoutTurnsGroupByRun() {
        // As saved before turns were recorded: tool rows, then the reply.
        let a = UUID(), b = UUID()
        let u = UUID(), t1 = UUID(), m1 = UUID(), t2 = UUID(), m2 = UUID(), m3 = UUID(), t3 = UUID(), m4 = UUID()
        let layout = QuietTranscript.layout([
            .init(id: u, kind: .user, author: nil, seq: 0),
            .init(id: t1, kind: .step, author: a),
            .init(id: m1, kind: .message, author: a, seq: 1),
            .init(id: t2, kind: .step, author: b),
            .init(id: m2, kind: .message, author: b, seq: 2),
            .init(id: m3, kind: .message, author: a, seq: 3),
            .init(id: t3, kind: .step, author: nil),
            .init(id: m4, kind: .message, author: nil, seq: 4),
        ])
        #expect(layout.rows == [u, m1, m2, m3, m4])
        #expect(layout.work == [m1: [t1], m2: [t2], m4: [t3]])
    }

    // MARK: Summaries and failures

    @Test func workSummary() {
        typealias Step = WorkSummary.Step
        #expect(WorkSummary.make([], elapsed: 3) == nil)
        let two = WorkSummary.make([Step(changed: "Lore/Hero.md", change: .edited), Step(), Step(changed: "Notes.md", change: .edited)], elapsed: 48)
        #expect(two?.text == "Edited Hero.md and Notes.md · 48s")
        #expect(two?.pieces.compactMap(\.file) == ["Lore/Hero.md", "Notes.md"])
        let many = WorkSummary.make(Array(repeating: Step(), count: 12), elapsed: 65)
        #expect(many?.text == "12 steps · 1m 05s")
        let created = WorkSummary.make((1...5).map { Step(changed: "n\($0).md", change: .created) }, elapsed: nil)
        #expect(created?.text == "Created n1.md, n2.md and 3 more")
        #expect(WorkSummary.make([Step(changed: "x.md", change: .edited, failed: true)], elapsed: nil)?.text == "1 step")
        #expect(WorkSummary.clock(7) == "0:07" && WorkSummary.clock(750) == "12:30" && WorkSummary.clock(3723) == "1:02:03")
        #expect(WorkSummary.duration(0.2) == "1s" && WorkSummary.duration(3700) == "1h 01m")
    }

    @Test func failureNotesArePlain() {
        #expect(QuietFailure.note(name: "Lorekeeper", reason: "You're offline. Connect to the internet and try again.")
                == "Lorekeeper couldn't finish: you're offline. Connect to the internet and try again.")
        #expect(QuietFailure.note(name: "Lorekeeper", reason: "Claude is overloaded right now.")
                == "Lorekeeper couldn't finish: Claude is overloaded right now.")
    }
}

/// The quiet chat in a running `ChatSession`: narration folds into steps,
/// the status shows from the moment the person sends, turns and their
/// timing are recorded and saved.
@MainActor @Suite struct QuietChatSessionTests {
    let root: URL
    let store: ChatStore
    let roster: [AgentProfile]

    init() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("quiet-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = Fixtures.makeFolder(in: base)
        store = ChatStore(archive: ChatArchive(directory: base.appendingPathComponent("Chats")),
                          permissions: PermissionStore(directory: base.appendingPathComponent("Permissions")))
        roster = AgentProfiles.load(workspace: root)
    }

    var lorekeeper: AgentProfile { roster.first { $0.name == "Lorekeeper" }! }

    func context(_ transport: AgentTransport) -> ChatTurnContext {
        ChatTurnContext(transport: transport, scope: FileScope(root: root), roster: roster, permissions: store.permissions)
    }

    func settle(_ session: ChatSession, until condition: () -> Bool = { false }) async throws {
        for _ in 0..<500 {
            if condition() { return }
            if !session.isResponding && !condition() {
                try await Task.sleep(for: .milliseconds(30))
                if !session.isResponding { return }
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test func narrationBecomesAWorkingNoteAndTheReplyAMessage() async throws {
        let transport = ScriptedTransport(steps: [
            .text("Let me check the reading list."),
            .tool("read_file", #"{"path": "Reading List.md"}"#),
            .text("Two books are unread."),
        ], wordDelay: .zero)
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("What's unread?", context: context(transport))
        // Received: the status shows before anything has come back.
        let thread = session.thread(for: lorekeeper.id)
        #expect(session.showsStatus(thread))
        #expect(thread.headline == nil)
        try await settle(session)

        let note = try #require(session.items.first { $0.kind == .note })
        #expect(note.text == "Let me check the reading list.")
        let step = try #require(session.items.first { $0.kind == .tool })
        #expect(step.tool == "read_file")
        #expect(step.input?.contains("Reading List.md") == true)
        let reply = try #require(session.items.last { $0.kind == .assistant })
        #expect(reply.text.trimmingCharacters(in: .whitespaces) == "Two books are unread.")
        // One turn: every item carries it and how long it ran.
        let turn = try #require(reply.turn)
        #expect(note.turn == turn && step.turn == turn)
        #expect(reply.elapsed != nil)
        // The transcript shows only the messages; the work sits behind the reply.
        let (_, layout) = session.quietLayout()
        #expect(!layout.rows.contains(note.id) && !layout.rows.contains(step.id))
        #expect(layout.work[reply.id] == [step.id, note.id].sorted { a, b in
            session.items.firstIndex { $0.id == a }! < session.items.firstIndex { $0.id == b }! })
        // The log other agents read has the reply, not the narration.
        let log = session.messages(from: 0, for: session.generic)
        #expect(log.contains { $0.text.contains("Two books are unread.") })
        #expect(!log.contains { $0.text.contains("Let me check") })
    }

    @Test func longTextBeforeAToolIsStillAMessage() async throws {
        let long = String(repeating: "This is a real update the person should read. ", count: 6)
        let transport = ScriptedTransport(steps: [.text(long), .tool("read_file", #"{"path": "Welcome.md"}"#), .text("Done.")],
                                          wordDelay: .zero)
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("Go", context: context(transport))
        try await settle(session)
        #expect(session.items.filter { $0.kind == .assistant }.count == 2)
        #expect(!session.items.contains { $0.kind == .note })
    }

    @Test func headlineFollowsTheToolAndSavedChatsKeepTheirTurns() async throws {
        let transport = ScriptedTransport(steps: [
            .slowTool("read_file", #"{"path": "Projects/Kyoto Trip.md"}"#, seconds: 0.6),
            .text("It's current."),
        ], wordDelay: .zero)
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("Is the trip note current?", context: context(transport))
        let thread = session.thread(for: lorekeeper.id)
        try await settle(session) { thread.headline != nil }
        #expect(thread.headline == "Reading Kyoto Trip.md…")
        try await settle(session)
        #expect(!session.showsStatus(thread))

        let restored = ChatSession(record: session.record)
        let step = try #require(restored.items.first { $0.kind == .tool })
        let original = try #require(session.items.first { $0.kind == .tool })
        #expect(step.turn == original.turn && step.tool == "read_file" && step.input == original.input && step.elapsed == original.elapsed)
    }

    @Test func stoppingOneAgentLeavesTheOthers() async throws {
        let storyboard = roster.first { $0.name == "Storyboard" }!
        let transport = ScriptedTransport(steps: [.slowTool("read_file", #"{"path": "Welcome.md"}"#, seconds: 5)], wordDelay: .zero)
        let session = store.newChat(agents: [lorekeeper, storyboard], workspace: root, model: ClaudeModel.opus.id)
        session.send("Both of you, look", context: context(transport))
        let lore = session.thread(for: lorekeeper.id), story = session.thread(for: storyboard.id)
        #expect(lore.isRunning && story.isRunning)
        session.stop(lore)
        try await settle(session) { !lore.isRunning }
        #expect(!lore.isRunning && !lore.stopping)
        #expect(story.isRunning)
        session.stop()
        try await settle(session)
    }

    @Test func movingAndRenamingDoNotAsk() async throws {
        let transport = ScriptedTransport(steps: [.tool("move_file", #"{"from": "Welcome.md", "to": "Hello.md"}"#), .text("Moved.")],
                                          wordDelay: .zero)
        let session = store.newChat(agents: [lorekeeper], workspace: root, model: ClaudeModel.opus.id)
        session.send("Archive the welcome note", context: context(transport))
        try await settle(session)
        #expect(!session.items.contains { $0.kind == .permission })
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("Hello.md").path))
    }
}
