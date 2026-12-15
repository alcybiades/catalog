import Foundation
import Testing
import ImageIO
import CatalogCore

/// CatalogCore's agent pieces without the app: permission rules, agent
/// profiles in the Mac's on-disk format, the turn lifecycle, file changes.
@Suite struct AgentCoreTests {
    let root: URL
    let scope: FileScope

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("core-\(UUID().uuidString)/Notes", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        scope = FileScope(root: root)
    }

    // MARK: Permission rules

    @Test func policyAsksOnlyForRiskyCalls() {
        let own = "agent-memories/Scout"
        func ask(_ tool: String, _ input: [String: Any]) -> PermissionAsk? {
            AgentPermissionPolicy.ask(tool: tool, input: input, scope: scope, agentFolder: own)
        }
        // Pre-approved: ordinary reads and writes in the folder, the agent's own folder.
        #expect(ask("write_file", ["path": "notes/a.md", "content": "x"]) == nil)
        #expect(ask("edit_file", ["path": "a.md", "old_text": "a", "new_text": "b"]) == nil)
        #expect(ask("write_file", ["path": "agent-memories/Scout/prefers-tea.md", "content": "x"]) == nil)
        #expect(ask("write_file", ["path": "agent-memories/scout/MEMORY.md", "content": "x"]) == nil)
        #expect(ask("read_file", ["path": "agent-memories/Other/MEMORY.md"]) == nil)
        // Asked: deleting, moving, another agent's folder, hidden files.
        let delete = ask("delete_file", ["path": "notes/old.md"])
        #expect(delete?.title == "Delete a file")
        #expect(delete?.subject == "notes/old.md")
        #expect(delete?.suggestion == PermissionRule(kind: .folder, value: "notes", write: true))
        #expect(ask("delete_file", ["path": "old.md"])?.suggestion == nil)
        let rename = ask("move_file", ["from": "notes/a.md", "to": "notes/b.md"])
        #expect(rename?.title == "Rename a file")
        #expect(rename?.paths == ["notes/a.md", "notes/b.md"])
        #expect(ask("move_file", ["from": "notes/a.md", "to": "archive/a.md"])?.suggestion == nil)
        let other = ask("edit_file", ["path": "agent-memories/Other/instructions.md", "old_text": "a", "new_text": "b"])
        #expect(other?.title == "Change another agent's files")
        #expect(other?.suggestion == PermissionRule(kind: .folder, value: "agent-memories/Other", write: true))
        #expect(AgentPermissionPolicy.ask(tool: "write_file", input: ["path": "agent-memories/Scout/x.md", "content": ""], scope: scope,
                                          agentFolder: nil) != nil)   // the generic assistant has no agent folder
        #expect(ask("write_file", ["path": ".obsidian/app.json", "content": "{}"])?.title == "Change a hidden file")
        // Escapes are the tools' to refuse, not a card's.
        #expect(ask("delete_file", ["path": "../outside.md"]) == nil)
    }

    @Test func rulesCoverOnlyWhatTheySay() {
        let ask = AgentPermissionPolicy.ask(tool: "delete_file", input: ["path": "notes/old/a.md"], scope: scope, agentFolder: nil)!
        #expect(AgentPermissionPolicy.covers([PermissionRule(kind: .folder, value: "notes", write: true)], ask))
        #expect(!AgentPermissionPolicy.covers([PermissionRule(kind: .folder, value: "notes", write: false)], ask))
        #expect(!AgentPermissionPolicy.covers([PermissionRule(kind: .folder, value: "note", write: true)], ask))   // prefix, not a folder
        #expect(!AgentPermissionPolicy.covers([PermissionRule(kind: .folder, value: "notes/old/a", write: true)], ask))
        #expect(AgentPermissionPolicy.covers([PermissionRule(kind: .tool, value: "delete_file")], ask))
        let move = AgentPermissionPolicy.ask(tool: "move_file", input: ["from": "notes/a.md", "to": "archive/a.md"], scope: scope, agentFolder: nil)!
        #expect(!AgentPermissionPolicy.covers([PermissionRule(kind: .folder, value: "notes", write: true)], move))   // both ends must be covered
    }

    @Test func permissionStoreIsPerFolderAndAgent() {
        let store = PermissionStore(directory: root.deletingLastPathComponent().appendingPathComponent("rules"))
        let agent = UUID()
        let rule = PermissionRule(kind: .folder, value: "notes", write: true)
        store.add(rule, folder: root, agent: agent)
        store.add(rule, folder: root, agent: agent)
        #expect(store.rules(folder: root, agent: agent) == [rule])
        #expect(store.rules(folder: root, agent: nil).isEmpty)
        #expect(store.rules(folder: root.deletingLastPathComponent(), agent: agent).isEmpty)
        store.remove(rule, folder: root, agent: agent)
        #expect(store.rules(folder: root, agent: agent).isEmpty)
    }

    @Test func toolsNeverDeleteWithoutApproval() async throws {
        try "x".write(to: root.appendingPathComponent("a.md"), atomically: true, encoding: .utf8)
        // No approver: refused, and the model is told why.
        var outcome = await AgentFileTools(scope: scope).run("delete_file", input: ["path": "a.md"])
        #expect(outcome.isError)
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("a.md").path))
        // Declined with a note.
        let declining = AgentFileTools(scope: scope, approve: { _ in .deny(note: "keep it") })
        outcome = await declining.run("delete_file", input: ["path": "a.md"])
        let text = outcome.content.compactMap { $0["text"] as? String }.joined()
        #expect(text.contains("The user declined") && text.contains("keep it"))
        #expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("a.md").path))
        // Allowed.
        outcome = await AgentFileTools(scope: scope, approve: { _ in .allowOnce }).run("delete_file", input: ["path": "a.md"])
        #expect(!outcome.isError)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("a.md").path))
    }

    @Test func savedCardsDecodeTheMacShape() throws {
        // As PR #80's Mac writes a card (and an older chat without the phone's `paths`).
        let json = #"{"kind":"tool","title":"Run a shell command","subject":"git status && rm -rf ~","suggestion":{"kind":"command","value":"git status"}}"#
        let ask = try JSONDecoder().decode(PermissionAsk.self, from: Data(json.utf8))
        #expect(ask.full == ask.subject)
        #expect(ask.suggestion?.label == "Commands starting with `git status`")
        #expect(ask.paths == nil)
    }

    // MARK: Profiles in the Mac's format

    /// agent.json exactly as the Mac's `AgentRoster.writeJSON` writes it.
    static let macAgentJSON = """
    {
      "avatar" : "avatar.png",
      "created" : "2026-11-02T09:30:00Z",
      "id" : "0D5A2F18-5D8A-4E0B-9A39-6C1F0F1C2B3A",
      "name" : "Cartographer",
      "tagline" : "Draws maps of everything."
    }

    """

    @Test func macProfileRoundTrips() throws {
        let folder = root.appendingPathComponent("agent-memories/Cartographer", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Self.macAgentJSON.write(to: folder.appendingPathComponent("agent.json"), atomically: true, encoding: .utf8)
        try "You draw maps.\n".write(to: folder.appendingPathComponent("instructions.md"), atomically: true, encoding: .utf8)
        try AgentProfiles.starterMemoryIndex.write(to: folder.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        try "Rivers first.\n".write(to: folder.appendingPathComponent("rivers-first.md"), atomically: true, encoding: .utf8)
        try Data([0x89, 0x50]).write(to: folder.appendingPathComponent("avatar.png"))

        let loaded = try #require(AgentProfiles.load(workspace: root).first)
        #expect(loaded.id == UUID(uuidString: "0D5A2F18-5D8A-4E0B-9A39-6C1F0F1C2B3A"))
        #expect(loaded.name == "Cartographer")
        #expect(loaded.tagline == "Draws maps of everything.")
        #expect(loaded.instructions == "You draw maps.\n")
        #expect(loaded.avatarURL?.lastPathComponent == "avatar.png")
        #expect(loaded.model == nil)
        #expect(AgentProfiles.memories(of: loaded).map(\.lastPathComponent) == ["MEMORY.md", "rivers-first.md"])

        // An edit on the phone writes the same format back, keeping every key it was given.
        let updated = try AgentProfiles.update(loaded, instructions: "  You draw maps of rivers.  ", tagline: nil, model: .some("claude-haiku-5-5"))
        #expect(updated.model == "claude-haiku-5-5")
        let written = try String(contentsOf: folder.appendingPathComponent("agent.json"), encoding: .utf8)
        #expect(written == """
        {
          "avatar" : "avatar.png",
          "created" : "2026-11-02T09:30:00Z",
          "id" : "0D5A2F18-5D8A-4E0B-9A39-6C1F0F1C2B3A",
          "model" : "claude-haiku-5-5",
          "name" : "Cartographer",
          "tagline" : "Draws maps of everything."
        }

        """)
        #expect(try String(contentsOf: folder.appendingPathComponent("instructions.md"), encoding: .utf8) == "You draw maps of rivers.\n")
        // Clearing the tagline and the model removes the keys, as the Mac does for the tagline.
        let cleared = try AgentProfiles.update(updated, tagline: "", model: .some(nil))
        #expect(cleared.tagline == "You draw maps of rivers.")
        let json = try #require(AgentProfiles.readJSON(in: folder))
        #expect(json["tagline"] == nil && json["model"] == nil && json["created"] as? String == "2026-11-02T09:30:00Z")
    }

    @Test func createWritesWhatTheMacReads() throws {
        let picture = try #require(Self.pngData(width: 900, height: 600))
        let made = try AgentProfiles.create(name: "  Krea: Bots/2 ", instructions: "Make short videos.", avatar: picture,
                                            model: "claude-sonnet-5-5", in: root, existing: [])
        #expect(made.name == "Krea Bots2")
        #expect(made.folderName == "Krea Bots2")
        let folder = made.directory
        #expect(try String(contentsOf: folder.appendingPathComponent("MEMORY.md"), encoding: .utf8) == AgentProfiles.starterMemoryIndex)
        #expect(try String(contentsOf: folder.appendingPathComponent("instructions.md"), encoding: .utf8) == "Make short videos.\n")
        let json = try #require(AgentProfiles.readJSON(in: folder))
        #expect(Set(json.keys) == ["id", "name", "created", "avatar", "model"])
        #expect(UUID(uuidString: json["id"] as? String ?? "") == made.id)
        #expect(ISO8601DateFormatter().date(from: json["created"] as? String ?? "") != nil)
        // The avatar is a square PNG of at most 512 pixels, as on the Mac.
        let avatar = try Data(contentsOf: folder.appendingPathComponent("avatar.png"))
        let source = try #require(CGImageSourceCreateWithData(avatar as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        #expect(image.width == image.height && image.width == 512)
        // Names collide ignoring case, as on the Mac.
        #expect(AgentProfiles.nameProblem("krea bots2", agents: [made], workspace: root) == "There’s already an agent named “Krea Bots2”.")
        #expect(AgentProfiles.nameProblem("...", agents: [], workspace: root) == AgentProfileError.invalidName.errorDescription)
        #expect(throws: AgentProfileError.self) { try AgentProfiles.create(name: "KREA BOTS2", instructions: "", in: root, existing: [made]) }
        try AgentProfiles.delete(made)
        #expect(AgentProfiles.load(workspace: root).isEmpty)
    }

    static func pngData(width: Int, height: Int) -> Data? {
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { return nil }
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }

    // MARK: Turn lifecycle

    @Test func lifecycleSuspendsResumesAndRetries() {
        var turn = TurnLifecycle()
        turn.start()
        turn.enteredBackground()
        turn.finish()
        #expect(turn.state == .finished)                       // made it within the background time

        turn = TurnLifecycle()
        turn.start()
        turn.enteredBackground()
        turn.backgroundTimeExpired()
        #expect(turn.canContinue)
        turn.finish()                                          // the cancelled task ending changes nothing
        #expect(turn.state == .suspended)
        turn.enteredForeground()
        var resumed = turn.resume()
        #expect(resumed)
        #expect(turn.isRunning)

        turn = TurnLifecycle()
        turn.start()
        turn.enteredBackground()
        turn.fail(URLError(.networkConnectionLost))
        #expect(turn.state == .suspended)                      // iOS cut the connection

        turn = TurnLifecycle()
        turn.start()
        turn.fail(URLError(.notConnectedToInternet))
        #expect(turn.state == .failed(message: "You're offline. Connect to the internet and try again.", retryable: true))
        resumed = turn.resume()
        #expect(resumed)

        turn = TurnLifecycle()
        turn.start()
        turn.fail(AgentError.rateLimited)
        #expect(turn.canRetry)
        turn.start()
        turn.fail(AgentError.invalidKey)
        #expect(!turn.canRetry)
        resumed = turn.resume()
        #expect(!resumed)

        turn = TurnLifecycle()
        turn.start()
        turn.backgroundTimeExpired()
        turn.stopByUser()                                      // dismissing the "continue" row
        #expect(turn.state == .stopped)
        #expect(TurnLifecycle.restored(wasRunning: false, suspended: true).canContinue)
        #expect(!TurnLifecycle.restored(wasRunning: false, suspended: false).canContinue)
    }

    // MARK: File changes and requests

    @Test func fileChangeDiffAndUndoRefusesAfterOutsideEdits() async throws {
        let url = root.appendingPathComponent("a.md")
        try (1...30).map { "line \($0)" }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let tools = AgentFileTools(scope: scope)
        let outcome = await tools.run("edit_file", input: ["path": "a.md", "old_text": "line 15", "new_text": "line fifteen"])
        let change = try #require(outcome.change)
        let diff = change.diff()
        #expect(diff.filter { $0.kind == .removed }.map(\.text) == ["line 15"])
        #expect(diff.filter { $0.kind == .added }.map(\.text) == ["line fifteen"])
        #expect(diff.contains { $0.kind == .gap })
        #expect(change.summary == "Edited a.md · +1 −1")
        // Someone edits the file afterwards: undo refuses rather than losing their change.
        try ((try String(contentsOf: url, encoding: .utf8)) + "\nmore").write(to: url, atomically: true, encoding: .utf8)
        #expect(change.undoProblem(in: scope) != nil)
        #expect(throws: (any Error).self) { try change.undo(in: scope) }

        let created = await tools.run("write_file", input: ["path": "new.md", "content": "hi"])
        #expect(created.change?.kind == .created)
        try created.change!.undo(in: scope)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("new.md").path))
    }

    @Test func promptJoinsATrailingUserMessage() {
        // A turn stopped before Claude answered leaves the history ending with
        // the user; the API rejects two user messages in a row.
        let history = [JSONValue(["role": "user", "content": [["type": "text", "text": "first"]]] as [String: Any])]
        let request = AgentTurnRequest(model: "claude-opus-5-5", systemPrompt: "", history: history, prompt: "second", scope: scope,
                                       attachments: [.text(name: "a.txt", text: "hello"), .pdf(name: "b.pdf", data: Data([1]))])
        let messages = request.historyWithPrompt()
        #expect(messages.count == 1)
        let content = messages[0]["content"] as? [[String: Any]] ?? []
        #expect(content.map { $0["type"] as? String } == ["text", "document", "text", "text"])
        #expect(content[2]["text"] as? String == "second")
        #expect((content[3]["text"] as? String)?.hasPrefix("<attachment name=\"a.txt\">") == true)
    }

    @Test func turnPromptLines() {
        let body = AgentTurnPrompt.body([.init(name: "User", text: "hi")], reason: .init(human: nil, mentionedBy: ["Scout", "Ada"], note: "Continue."))
        #expect(body == "User: hi\n\n@Scout and @Ada mentioned you. Continue.")
    }
}
