import Foundation
import CatalogCore

/// Staged quiet-chat scenes for screenshots and recordings (test mode,
/// with `-fixtures`): `-stage <scene>` adds a third fixture agent
/// (Cartographer), opens a chat for the scene, sends its prompt, and answers
/// through a `ScriptedTransport` whose pauses and slow tools hold each state
/// long enough to capture. See docs/ios-agents.md, "Quiet chat".
///
///     working    one agent: received, dots, headlines swapping, then held on a headline
///     flow       one agent works, a narration note folds away, the reply lands (then the chat is quiet)
///     two        a group: two agents working at once
///     crowd      a group of three working: the crowd indicator
///     continue   an agent's message, then it keeps working under it
///     card       an agent waits on a delete approval
///     failure    an agent can't finish (overloaded), with Retry
///     stopping   Stop pressed (`-stage-stop 3`) on a run that takes a while to end
enum QuietStage {
    static let chatID = UUID(uuidString: "1B2C3D4E-0000-4000-8000-0000000000AA")!
    static let cartographerID = UUID(uuidString: "8B3C4D5E-2F30-4B6C-9D7E-8F9A0B1C2D3E")!

    static let scenes = ["working", "flow", "two", "crowd", "continue", "card", "failure", "stopping"]

    /// A third agent, so a group can show the crowd indicator.
    static func addCartographer(to root: URL) {
        let folder = root.appendingPathComponent("agent-memories/Cartographer", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? """
        {"id": "\(cartographerID.uuidString)", "name": "Cartographer", "tagline": "Maps routes and places for trips."}
        """.write(to: folder.appendingPathComponent("agent.json"), atomically: true, encoding: .utf8)
        try? "You map routes and places for the user's trips.\n".write(to: folder.appendingPathComponent("instructions.md"),
                                                                        atomically: true, encoding: .utf8)
        try? "# Memory index\n".write(to: folder.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
    }

    private static let lorekeeper = Fixtures.agentID
    private static let storyboard = Fixtures.storyboardID

    /// The scene's chat: who is in it, with a little history above.
    static func chat(_ scene: String, workspace: URL) -> ChatRecord {
        let agents: [UUID] = switch scene {
        case "two", "continue": [lorekeeper, storyboard]
        case "crowd": [lorekeeper, storyboard, cartographerID]
        default: [lorekeeper]
        }
        let earlier = UUID()
        var items: [ChatRecord.Item] = [
            .init(kind: "user", text: "Morning! Is the Kyoto trip note up to date?", seq: 0),
            .init(kind: "tool", text: "Read Projects/Kyoto Trip.md", author: lorekeeper, turn: earlier, tool: "read_file",
                  input: "{\n  \"path\" : \"Projects/Kyoto Trip.md\"\n}"),
            .init(kind: "assistant", text: "Mostly. The hotel and the temple list are current; the day-by-day plan still stops at Wednesday.",
                  author: lorekeeper, seq: 1, turn: earlier, elapsed: 9),
        ]
        if agents.count > 1 {
            items.append(.init(kind: "assistant", text: "I can storyboard the Thursday walk once the plan is in.", author: storyboard, seq: 2))
        }
        // Everyone has read the history: cursors sit at the next message number.
        let read = items.compactMap(\.seq).count
        var threads: [String: ChatRecord.Thread] = [ChatRecord.genericThread: .init(cursor: read)]
        for agent in agents { threads[agent.uuidString] = .init(cursor: read) }
        return ChatRecord(id: chatID, lastActivity: Date(), items: items, threads: threads, participants: agents,
                          workspace: workspace, model: ClaudeModel.opus.id, title: "Kyoto")
    }

    /// What the scene's person sends.
    static func prompt(_ scene: String) -> String {
        switch scene {
        case "two": "Can you both look over the Kyoto plan?"
        case "crowd": "Everyone: let's plan Thursday in Kyoto."
        case "continue": "@Lorekeeper what's still unread on my list?"
        case "card": "Please tidy up the old budget."
        case "failure": "Summarize my reading list."
        case "stopping": "Reorganize the Projects folder."
        default: "Can you finish the day-by-day plan?"
        }
    }

    static func transport(_ scene: String) -> ScriptedTransport {
        var transport = ScriptedTransport(wordDelay: .milliseconds(35)) { request in
            steps(scene, agent: request.agentName ?? "", request: request)
        }
        if scene == "stopping" { transport.stopDelay = 600 }
        return transport
    }

    private static let summary = ##"{"path": "Projects/Kyoto Summary.md", "content": "# Kyoto, day by day\n\n- Thu: Philosopher's path, Ginkaku-ji\n- Fri: Nishiki market, Gion at dusk\n"}"##

    static func steps(_ scene: String, agent: String, request: AgentTurnRequest) -> [ScriptedTransport.Step] {
        let forever = 600.0
        switch (scene, agent) {
        case ("working", _):
            return [.pause(1.6),
                    .slowTool("read_file", #"{"path": "Reading List.md"}"#, seconds: 2.2),
                    .text("Let me check the trip note too."),
                    .slowTool("read_file", #"{"path": "Projects/Kyoto Trip.md"}"#, seconds: 2.2),
                    .slowTool("search_files", #"{"query": "Thursday"}"#, seconds: 2.0),
                    .slowTool("write_file", summary, seconds: forever)]
        case ("flow", _):
            return [.pause(1.2),
                    .slowTool("read_file", #"{"path": "Projects/Kyoto Trip.md"}"#, seconds: 1.6),
                    .text("Let me look at what's planned so far."),
                    .slowTool("search_files", #"{"query": "Thursday"}"#, seconds: 1.4),
                    .slowTool("write_file", summary, seconds: 1.6),
                    .text("Done. Thursday is the **Philosopher's path** and Ginkaku-ji, Friday is Nishiki market with Gion at dusk. It's all in *Projects/Kyoto Summary.md*.")]
        case ("two", "Lorekeeper"):
            return [.pause(0.9), .slowTool("read_file", #"{"path": "Projects/Kyoto Trip.md"}"#, seconds: forever)]
        case ("two", "Storyboard"):
            return [.pause(2.4), .slowTool("read_file", #"{"path": "Projects/Kyoto Clip.md"}"#, seconds: 1.4),
                    .slowTool("edit_file", #"{"path": "Projects/Kyoto Clip.md", "old_text": "x", "new_text": "y"}"#, seconds: forever)]
        case ("crowd", "Lorekeeper"):
            return [.pause(0.8), .slowTool("read_file", #"{"path": "Projects/Kyoto Trip.md"}"#, seconds: 4.5),
                    .slowTool("search_files", #"{"query": "Thursday"}"#, seconds: forever)]
        case ("crowd", "Storyboard"):
            return [.pause(1.8), .slowTool("read_file", #"{"path": "Projects/Kyoto Clip.md"}"#, seconds: forever)]
        case ("crowd", _):
            return [.pause(2.8), .slowTool("list_directory", #"{"path": "Projects"}"#, seconds: 3.5),
                    .slowTool("write_file", ##"{"path": "Projects/Kyoto Map.md", "content": "# Map\n"}"##, seconds: forever)]
        case ("continue", "Lorekeeper"):
            return [.slowTool("tables_read", #"{"path": "Reading List.md"}"#, seconds: 1.2),
                    .text("Two books are still unread: *The Left Hand of Darkness* and *Middlemarch*. I'll put them on this week's plan."),
                    .pause(1.6),
                    .slowTool("edit_file", #"{"path": "Projects/Kyoto Trip.md", "old_text": "x", "new_text": "y"}"#, seconds: forever)]
        case ("failure", _):
            return [.pause(0.8), .slowTool("read_file", #"{"path": "Reading List.md"}"#, seconds: 1.4), .fail(.overloaded)]
        case ("stopping", _):
            return [.pause(0.8), .slowTool("list_directory", #"{"path": "Projects"}"#, seconds: forever)]
        default:
            return ScriptedTransport.demoRouter.script?(request) ?? []
        }
    }
}
