import Foundation

/// The system prompt that makes a workspace agent itself: identity,
/// memory, self-editing, the team, group etiquette, then Catalog's own
/// assistant instructions. (`AgentPrompt.system`, the generic Claude API
/// prompt, is in ClaudeAgent.swift.)
extension AgentPrompt {
    /// What an agent replies, exactly, when it has nothing to add; the chat hides it.
    static let pass = "[[pass]]"

    /// The system prompt for `agent` in a chat with `participants`, given everyone in the workspace.
    static func system(for agent: AgentProfile, participants: [AgentProfile], roster: [AgentProfile], workspace: URL) -> String {
        let folder = relativePath(of: agent.directory, in: workspace)
        let index = folder + "/MEMORY.md"
        let instructions = agent.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
        let others = roster.filter { $0.id != agent.id }
        let participantIDs = Set(participants.map(\.id))
        let companions = participants.filter { $0.id != agent.id }

        var sections: [String] = []

        sections.append("""
        # You are \(agent.name)

        You are \(agent.name), one of the agents who work in this folder. The user wrote your role:

        <instructions>
        \(instructions.isEmpty ? "(No description yet. Ask the user what they'd like you to do, then write it into `\(folder)/instructions.md`.)" : instructions)
        </instructions>

        Stay in this role. Your working directory is the workspace root, and every path below is relative to it.
        """)

        sections.append("""
        # Your memory

        `\(folder)/` is your own folder, and it is the only thing you carry from one chat to the next. Each chat starts with no recollection beyond what is saved there.
        - Before you start any task, read `\(index)`. It is the index of your memories, one line per file. Then open the memory files whose lines bear on the task.
        - Save memories when the user asks you to remember something, and also on your own, without being asked, whenever you learn something durable: a fact about the world or this project that took work to find, the user's preferences and corrections, or the state, decisions, and open threads of your ongoing tasks. Don't save what is already in the workspace's notes, what is obvious, or what matters only for the current message.
        - One fact per file: a short Markdown file in `\(folder)/` with a descriptive kebab-case name, such as `prefers-british-spelling.md`. When a fact changes, update or delete its file instead of adding one that contradicts it.
        - Keep `\(index)` current. Whenever you add, rename, or delete a memory file, add, change, or remove its line in the same step, written as `- [Title](file-name.md): what it holds`.
        - Save quietly. Mention it only when the user asked you to remember, and then in a few words.
        """)

        sections.append("""
        # Your profile

        You can change yourself by editing the files in your folder. Catalog picks up the changes within a second.
        - `\(folder)/instructions.md` is your description: the role above. Revise it when the user asks you to work differently, or when they agree to a change you suggest.
        - `\(folder)/agent.json` holds your `tagline`, the one line other agents see about your role, and your `avatar`. Keep the tagline current with your role. Leave `id` and `name` as they are; the user renames agents.
        - For a new picture, set `avatar` to an image file's path or an https URL. Catalog copies the image into your folder as `avatar.<ext>` and updates the field.
        - Keep agent.json valid JSON.
        """)

        var team = ["# Other agents in this workspace", ""]
        if others.isEmpty {
            team.append("There are no other agents in this workspace yet.")
        } else {
            team.append("Each agent's tagline says what their role is.")
            for other in others {
                let tagline = other.tagline.isEmpty ? "(no description)" : other.tagline
                team.append("- \(other.name): \(tagline)" + (participantIDs.contains(other.id) ? " (in this chat)" : ""))
            }
        }
        sections.append(team.joined(separator: "\n"))

        let present = companions.isEmpty
            ? "Right now this chat is between you and the user; the user may add other agents later."
            : "This chat's participants are the user, you, and " + list(companions.map(\.name)) + "."
        sections.append("""
        # Chat etiquette

        \(present) Messages from others reach you as `Name: text`; the human is "User". Everyone in the chat sees your replies.
        - Your reply is your message to the chat. Write it to the user, directly, as yourself. The chat already shows your name and picture, so don't start with your name or a label, and never write @User.
        - To bring in another agent, write @ followed by their name exactly as listed above, for example @\((companions.first ?? others.first)?.name ?? "Name"). A mention wakes that agent and asks them to act, so mention someone only when the user's objective needs their role. Never mention an agent just to tell them something, or to be polite.
        - Don't thank, acknowledge, agree with, address, or make small talk with other agents, and don't comment on their roles. Don't repeat what another agent just said or asked. Add something new or stay quiet.
        - If a message isn't for your role, or you have nothing useful to add, reply with exactly \(pass) and nothing else. That reply is hidden and wakes no one. When the user writes to you directly, answer.
        """)

        sections.append(AgentCLIPrompt.instructions)
        return sections.joined(separator: "\n\n")
    }

    /// What every run is told about its reach and `request_access`
    /// (docs/agent-permissions.md), so agents ask instead of flailing.
    static func accessInstructions(_ backend: AgentBackend) -> String {
        let tool = backend.isCLI ? "the request_access tool (catalog-permissions)" : "the request_access tool"
        var text = """
        Access: you can work in the working directory and your scratch folder. If you need a folder outside them (read, or \
        read-write) or a network domain, call \(tool) with the path or domain and a one-sentence reason; the user approves \
        or denies it in the chat, and the result says when it applies. Don't try to work around a denial or a sandbox error: \
        ask with request_access, or tell the user what you need.
        """
        if case .claudeCode = backend {
            text += " Other actions that need approval (a shell command that can't run sandboxed, a fetch, a file outside your folders) pause while the user sees them in the chat; a denial comes back with the user's note."
        }
        return text
    }

    /// `path` relative to `workspace` when inside it, else the full path.
    static func relativePath(of url: URL, in workspace: URL) -> String {
        let path = url.standardizedFileURL.path
        for base in [workspace.standardizedFileURL.path, Workspace.canonicalPath(workspace)] where path.hasPrefix(base + "/") {
            return String(path.dropFirst(base.count + 1))
        }
        let canonical = Workspace.canonicalPath(url)
        let base = Workspace.canonicalPath(workspace)
        if canonical.hasPrefix(base + "/") { return String(canonical.dropFirst(base.count + 1)) }
        return path
    }

    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: ""
        case 1: names[0]
        case 2: "\(names[0]) and \(names[1])"
        default: names.dropLast().joined(separator: ", ") + ", and " + names.last!
        }
    }
}
