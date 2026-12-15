import Foundation
import Testing
import CatalogCore

@Suite struct MarkdownTests {
    @Test func blocks() {
        let text = """
        ---
        title: x
        ---
        # Title

        Some *text*
        continued.

        - [ ] open
        - [x] done
          more
        1. first

        | A | B |
        | :-: | --: |
        | 1 | 2 |

        > quoted

        ```swift
        let x = 1
        ```

        ---

        ![alt](pic.png)
        """
        let kinds = MarkdownBlocks.parse(text).map(\.kind)
        let expected: [MarkdownBlocks.Kind] = [
            .heading(level: 1, text: "Title"),
            .paragraph("Some *text*\ncontinued."),
            .listItem(depth: 0, marker: "•", task: false, text: "open"),
            .listItem(depth: 0, marker: "•", task: true, text: "done more"),
            .listItem(depth: 0, marker: "1.", task: nil, text: "first"),
            .table(.init(headers: ["A", "B"], alignments: [.center, .right], rows: [["1", "2"]], name: nil)),
            .quote("quoted"),
            .code(language: "swift", text: "let x = 1"),
            .rule,
            .image(alt: "alt", source: "pic.png"),
        ]
        #expect(kinds == expected)
        // Lines point at the source, for toggling tasks.
        #expect(MarkdownBlocks.parse(text)[2].line == 8)
    }

    @Test func toggleTaskKeepsBytes() {
        let crlf = "# T\r\n- [ ] a\r\n- [x] b\r\n"
        #expect(TaskList.toggled(crlf, line: 1, checked: true) == "# T\r\n- [x] a\r\n- [x] b\r\n")
        #expect(TaskList.toggled(crlf, line: 2, checked: false) == "# T\r\n- [ ] a\r\n- [ ] b\r\n")
        #expect(TaskList.toggled(crlf, line: 0, checked: true) == nil)
        #expect(TaskList.toggled("1. [ ] x", line: 0, checked: true) == "1. [x] x")
    }
}

@Suite struct FormatTests {
    /// A chat file as the Mac writes it (no `model`) reads here, and ours
    /// keeps the Mac's fields.
    @Test func macChatFileReads() throws {
        let json = """
        {"backend":"claude-api","id":"0F8E2C1A-1111-4222-8333-944455566677","isUnread":false,
         "items":[{"id":"0F8E2C1A-1111-4222-8333-944455566678","kind":"user","status":"done","text":"Hi"},
                  {"author":"6F1E2A64-0B6B-4C1D-9C55-2B1D3C4E5F60","id":"0F8E2C1A-1111-4222-8333-944455566679","kind":"assistant","seq":2,"status":"done","text":"Hello"}],
         "lastActivity":"2026-11-01T10:00:00.000Z","participants":["6F1E2A64-0B6B-4C1D-9C55-2B1D3C4E5F60"],"schema":1,
         "threads":{"6F1E2A64-0B6B-4C1D-9C55-2B1D3C4E5F60":{"cursor":2,"history":[{"role":"user","content":"Hi"}]}},
         "workspace":"file:///tmp/Notes/"}
        """
        let record = try ChatArchive.decode(Data(json.utf8))
        #expect(record.items.count == 2)
        #expect(record.items[1].seq == 2)
        #expect(record.participants?.first?.uuidString == "6F1E2A64-0B6B-4C1D-9C55-2B1D3C4E5F60")
        #expect(record.model == nil)
        let again = try ChatArchive.decode(ChatArchive.encode(record))
        #expect(again == record)
    }

    @Test func archiveRoundTrip() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("chats-\(UUID().uuidString)")
        let archive = ChatArchive(directory: directory)
        let record = ChatRecord(items: [.init(kind: "user", text: "**Hello** there")], model: ClaudeModel.haiku.id)
        archive.save(record)
        let loaded = archive.loadAll()
        #expect(loaded.count == 1)
        #expect(loaded[0].id == record.id && loaded[0].items == record.items && loaded[0].model == record.model)
        // Dates keep millisecond precision, as on the Mac.
        #expect(abs(loaded[0].lastActivity.timeIntervalSince(record.lastActivity)) < 0.001)
        #expect(ChatSummary.preview(of: loaded[0].items) == "You: Hello there")
    }

    @Test func agentFoldersRead() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent("ws-\(UUID().uuidString)")
        let a = workspace.appendingPathComponent("agent-memories/Lorekeeper")
        let b = workspace.appendingPathComponent("agent-memories/No Id")
        let broken = workspace.appendingPathComponent("agent-memories/Broken")
        for folder in [a, b, broken] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        try #"{"id": "6F1E2A64-0B6B-4C1D-9C55-2B1D3C4E5F60", "name": "Lorekeeper", "avatar": "../../escape.png"}"#
            .write(to: a.appendingPathComponent("agent.json"), atomically: true, encoding: .utf8)
        try "# Role\n\nKeeps the notes tidy. Also other things.".write(to: a.appendingPathComponent("instructions.md"), atomically: true, encoding: .utf8)
        try Data([0x89]).write(to: a.appendingPathComponent("avatar.png"))
        try #"{"name": "Scout"}"#.write(to: b.appendingPathComponent("agent.json"), atomically: true, encoding: .utf8)
        try "not json".write(to: broken.appendingPathComponent("agent.json"), atomically: true, encoding: .utf8)

        let agents = AgentProfiles.load(workspace: workspace)
        #expect(agents.map(\.name) == ["Lorekeeper", "Scout"])
        #expect(agents[0].tagline == "Keeps the notes tidy.")
        #expect(agents[0].avatarURL?.lastPathComponent == "avatar.png")
        // Same id the Mac derives for a folder without one.
        #expect(agents[1].id == AgentProfiles.stableID(for: "No Id"))
        #expect(AgentProfiles.agent(named: "@lorekeeper", in: agents)?.name == "Lorekeeper")
        let prompt = AgentPrompts.system(for: agents[0], participants: [agents[0]], roster: agents, workspace: workspace)
        #expect(prompt.contains("agent-memories/Lorekeeper/MEMORY.md"))
        #expect(prompt.contains("- Scout:"))
    }

    @Test func themesMatchTheMac() {
        #expect(ThemeKind.allCases.map(\.title) == ["Plasma", "Dark", "Dark Glass", "Light", "Light Glass", "Paper"])
        #expect(ThemePalette.plasma.foreground.hexString == "63D0FF")
        #expect(ThemePalette.paper.background.hexString == "F6EFDF")
        #expect(ThemePalette.lightGlass.backgroundOpacity == 0.72)
        #expect(ThemeKind.plasma.isGlass && ThemeKind.darkGlass.isGlass && ThemeKind.lightGlass.isGlass)
        #expect(!ThemeKind.dark.isGlass && !ThemeKind.light.isGlass && !ThemeKind.paper.isGlass)
        #expect(ThemeKind(argument: "dark-glass") == .darkGlass)
    }

    @Test func fileKinds() {
        func kind(_ name: String) -> FileKind { FileKind.classify(URL(fileURLWithPath: "/x/" + name), isDirectory: false) }
        #expect(kind("a.md") == .markdown)
        #expect(kind("a.txt") == .markdown)
        #expect(kind("a.PNG") == .image)
        #expect(kind("a.pdf") == .pdf)
        #expect(kind("a.mov") == .video)
        #expect(kind("a.m4a") == .audio)
        #expect(kind("a.usdz") == .model)
        #expect(kind("a.xlsx") == .spreadsheet)
        #expect(kind("a.docx") == .document)
        #expect(kind("a.json") == .text)
        #expect(kind("a.zzz") == .other)
        #expect(FileKind.classify(URL(fileURLWithPath: "/x/b.pages"), isDirectory: true) == .document)
    }
}

@Suite struct CoordinatedFileTests {
    let folder: URL

    init() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    @Test func manage() throws {
        let note = try CoordinatedFiles.create(named: "Idea", in: folder, directory: false, markdown: true)
        #expect(note.lastPathComponent == "Idea.md")
        #expect(throws: CoordinatedFiles.Failure.self) { try CoordinatedFiles.create(named: "Idea.md", in: folder, directory: false) }
        #expect(throws: CoordinatedFiles.Failure.self) { try CoordinatedFiles.create(named: "../x", in: folder, directory: false) }
        #expect(throws: CoordinatedFiles.Failure.self) { try CoordinatedFiles.create(named: ".hidden", in: folder, directory: false) }
        let sub = try CoordinatedFiles.create(named: "Sub", in: folder, directory: true)
        let renamed = try CoordinatedFiles.rename(note, to: "Better.md")
        try CoordinatedFiles.move(renamed, to: sub.appendingPathComponent("Better.md"))
        #expect(throws: CoordinatedFiles.Failure.self) { try CoordinatedFiles.move(sub, to: sub.appendingPathComponent("Inner")) }
        #expect(FileManager.default.fileExists(atPath: sub.appendingPathComponent("Better.md").path))
        try CoordinatedFiles.delete(sub)
        #expect(!FileManager.default.fileExists(atPath: sub.path))
        #expect(FileNames.available("Untitled", extension: "md", in: folder) == "Untitled.md")
    }

    @Test func writeRefusesConflicts() throws {
        let url = folder.appendingPathComponent("n.md")
        try CoordinatedFiles.write(Data("one".utf8), to: url)
        let read = try CoordinatedFiles.read(url)
        try "changed elsewhere".write(to: url, atomically: true, encoding: .utf8)
        #expect(throws: CoordinatedFiles.Conflict.self) { try CoordinatedFiles.write(Data("two".utf8), to: url, expected: read) }
        #expect(try CoordinatedFiles.readText(url) == "changed elsewhere")
    }

    @Test func listingHidesDotFilesAndMapsCloudPlaceholders() throws {
        try "x".write(to: folder.appendingPathComponent(".DS_Store"), atomically: true, encoding: .utf8)
        try "x".write(to: folder.appendingPathComponent(".Remote Note.md.icloud"), atomically: true, encoding: .utf8)
        try "x".write(to: folder.appendingPathComponent("Local.md"), atomically: true, encoding: .utf8)
        let entries = FileSort.name.sorted(try CoordinatedFiles.list(folder))
        #expect(entries.map(\.name) == ["Local.md", "Remote Note.md"])
        #expect(entries[1].cloud == .notDownloaded)
        #expect(entries[1].kind == .markdown)
        #expect(CoordinatedFiles.search("remote", in: folder).isEmpty) // placeholders are hidden files
        #expect(CoordinatedFiles.search("local", in: folder).map(\.name) == ["Local.md"])
    }
}
