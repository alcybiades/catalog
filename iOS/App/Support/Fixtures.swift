import UIKit
import CatalogCore

/// Synthetic content for test mode (`-fixtures`): a small notes folder with
/// headings, tasks, tables (one wide), an image, a spreadsheet, a subfolder
/// and two workspace agents in the Mac's format, plus three staged chats
/// (one with an agent, one with Claude, a pinned group with a handoff).
enum Fixtures {
    static let agentID = UUID(uuidString: "6F1E2A64-0B6B-4C1D-9C55-2B1D3C4E5F60")!
    static let storyboardID = UUID(uuidString: "7A2B3C4D-1E2F-4A5B-8C6D-7E8F9A0B1C2D")!

    static func makeFolder(in parent: URL) -> URL {
        let root = parent.appendingPathComponent("Notes", isDirectory: true)
        let manager = FileManager.default
        try? manager.createDirectory(at: root.appendingPathComponent("Projects"), withIntermediateDirectories: true)
        write(welcome, to: root.appendingPathComponent("Welcome.md"))
        write(readingList, to: root.appendingPathComponent("Reading List.md"))
        write(kyoto, to: root.appendingPathComponent("Projects/Kyoto Trip.md"))
        // What the staged group chat's Storyboard wrote.
        write("# Kyoto clip (10 s)\n\n1. Torii gates at sunrise\n2. Philosopher's path, slow pan\n3. Nishiki market close-ups\n",
              to: root.appendingPathComponent("Projects/Kyoto Clip.md"))
        write("Item,Qty,Price\nTea,2,4.50\nNotebook,1,12.00\n", to: root.appendingPathComponent("Budget.csv"))
        try? image(size: CGSize(width: 1200, height: 800), hue: 0.58).pngData()?.write(to: root.appendingPathComponent("Harbor.png"))
        ViewerFixtures.write(into: root)

        let agent = root.appendingPathComponent("agent-memories/Lorekeeper", isDirectory: true)
        try? manager.createDirectory(at: agent, withIntermediateDirectories: true)
        write("""
        {"id": "\(agentID.uuidString)", "name": "Lorekeeper", "tagline": "Keeps the reading list and research notes tidy.", "avatar": "avatar.png"}
        """, to: agent.appendingPathComponent("agent.json"))
        write("You keep the reading list and research notes tidy, and you summarize what's new.\n", to: agent.appendingPathComponent("instructions.md"))
        write("# Memory index: one line per memory file in this folder, as - [Title](file.md): what it holds.\n", to: agent.appendingPathComponent("MEMORY.md"))
        try? image(size: CGSize(width: 256, height: 256), hue: 0.08).pngData()?.write(to: agent.appendingPathComponent("avatar.png"))

        // A second agent, as the Mac writes one, with the phone's optional model.
        let storyboard = root.appendingPathComponent("agent-memories/Storyboard", isDirectory: true)
        try? manager.createDirectory(at: storyboard, withIntermediateDirectories: true)
        write("""
        {
          "created" : "2026-11-02T09:30:00Z",
          "id" : "\(storyboardID.uuidString)",
          "model" : "claude-sonnet-5-5",
          "name" : "Storyboard",
          "tagline" : "Turns notes into shot lists and short video outlines."
        }

        """, to: storyboard.appendingPathComponent("agent.json"))
        write("You turn notes into shot lists and outlines for short videos. Keep shots concrete and short.\n", to: storyboard.appendingPathComponent("instructions.md"))
        write("# Memory index: one line per memory file in this folder, as - [Title](file.md): what it holds.\n\n- [Clip length](clip-length.md): the user prefers clips under 15 seconds\n", to: storyboard.appendingPathComponent("MEMORY.md"))
        write("The user prefers clips under 15 seconds.\n", to: storyboard.appendingPathComponent("clip-length.md"))
        return root
    }

    static func chats(workspace: URL) -> [ChatRecord] {
        let now = Date()
        let withAgent = ChatRecord(
            id: UUID(uuidString: "1B2C3D4E-0000-4000-8000-000000000001")!, lastActivity: now.addingTimeInterval(-300), isUnread: true,
            items: [
                .init(kind: "user", text: "What's left on my reading list?"),
                .init(kind: "tool", text: "Listed 1 table in Reading List.md", url: workspace.appendingPathComponent("Reading List.md"), author: agentID),
                .init(kind: "assistant", text: "Two books are still **unread**:\n\n- *The Left Hand of Darkness*\n- *Middlemarch*\n\nWant me to mark one as started?", author: agentID),
            ],
            threads: [agentID.uuidString: .init()], participants: [agentID], workspace: workspace, model: ClaudeModel.opus.id)
        let generic = ChatRecord(
            id: UUID(uuidString: "1B2C3D4E-0000-4000-8000-000000000002")!, lastActivity: now.addingTimeInterval(-26 * 3600),
            items: [
                .init(kind: "user", text: "Draft a packing list for the Kyoto trip"),
                .init(kind: "tool", text: "Edited Projects/Kyoto Trip.md", url: workspace.appendingPathComponent("Projects/Kyoto Trip.md")),
                .init(kind: "assistant", text: "Added a **Packing** section to `Projects/Kyoto Trip.md` with eight items."),
            ],
            workspace: workspace, model: ClaudeModel.sonnet.id)
        let group = ChatRecord(
            id: UUID(uuidString: "1B2C3D4E-0000-4000-8000-000000000003")!, lastActivity: now.addingTimeInterval(-3600),
            items: [
                .init(kind: "user", text: "@Lorekeeper can we get a short video of the Kyoto plan?", seq: 0),
                .init(kind: "assistant", text: "I'll gather the Kyoto notes. @Storyboard, please turn *Projects/Kyoto Trip.md* into a short clip outline.", author: agentID, seq: 1),
                .init(kind: "tool", text: "Created Projects/Kyoto Clip.md", url: workspace.appendingPathComponent("Projects/Kyoto Clip.md"), author: storyboardID,
                      change: FileChange(kind: .created, path: "Projects/Kyoto Clip.md", after: "# Kyoto clip (10 s)\n\n1. Torii gates at sunrise\n2. Philosopher's path, slow pan\n3. Nishiki market close-ups\n")),
                .init(kind: "assistant", text: "Outlined a three-shot, 10-second clip in `Projects/Kyoto Clip.md`. @Lorekeeper, it's ready for your trip notes.", author: storyboardID, seq: 2),
                .init(kind: "assistant", text: "Storyboard's outline is in **Projects/Kyoto Clip.md**: torii gates, the philosopher's path, then the market.", author: agentID, seq: 3),
            ],
            threads: [agentID.uuidString: .init(cursor: 4), storyboardID.uuidString: .init(cursor: 4), ChatRecord.genericThread: .init(cursor: 4)],
            participants: [agentID, storyboardID], workspace: workspace, model: ClaudeModel.opus.id, pinned: true)
        return [withAgent, generic, group]
    }

    private static func write(_ text: String, to url: URL) {
        try? text.write(to: url, atomically: true, encoding: .utf8)
    }

    /// An abstract picture (soft gradient and circles), generated rather than shipped.
    static func image(size: CGSize, hue: CGFloat) -> UIImage {
        UIGraphicsImageRenderer(size: size).image { context in
            let cg = context.cgContext
            let colors = [UIColor(hue: hue, saturation: 0.55, brightness: 0.85, alpha: 1).cgColor,
                          UIColor(hue: hue + 0.12, saturation: 0.6, brightness: 0.45, alpha: 1).cgColor] as CFArray
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1])!
            cg.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
            for index in 0..<5 {
                let d = size.width * (0.18 + CGFloat(index) * 0.06)
                UIColor(white: 1, alpha: 0.12).setFill()
                cg.fillEllipse(in: CGRect(x: size.width * CGFloat(index) / 5, y: size.height * (0.55 - CGFloat(index) * 0.08), width: d, height: d))
            }
        }
    }

    static let welcome = """
    # Welcome to Catalog

    This folder is a **sample** for the simulator. Notes are plain *Markdown* files, so the Mac app, the phone and your agents all read the same thing.

    ## This week

    - [x] Pick a notes folder
    - [ ] Try the reading view and the editor
    - [ ] Ask an agent to summarize the reading list

    ## Trips

    | Name | City | Month | Budget | Notes |
    | ---- | ---- | ----- | -----: | ----- |
    | Spring | Kyoto | April | 2,400 | Temples, gardens and the philosopher's path |
    | Summer | Lisbon | July | 1,800 | Trams, tiles, and the Atlantic coast at Cascais |
    | Autumn | Montréal | October | 1,200 | Maple season; the old port; bagels at dawn |

    > Files are the source of truth: agents edit them with the same tools you use.

    ```swift
    let greeting = "Hello from Catalog"
    ```

    ---

    ![Harbor](Harbor.png)
    """

    static let readingList = """
    # Reading List

    <!-- table: Books -->
    | Title | Author | Status |
    | ----- | ------ | ------ |
    | **The Left Hand of Darkness** | Ursula K. Le Guin | unread |
    | Middlemarch | George Eliot | unread |
    | The Remains of the Day | Kazuo Ishiguro | read |
    | Piranesi | Susanna Clarke | read |
    """

    static let kyoto = """
    # Kyoto Trip

    ## Plan

    1. Fushimi Inari at sunrise
    2. Philosopher's path
    3. Nishiki market

    ## Packing

    - [ ] Rail pass
    - [ ] Walking shoes
    """
}
