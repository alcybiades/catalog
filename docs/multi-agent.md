# Multi-agent chats: architecture (v1)

Catalog's sidebar assistant becomes a set of chats, each with zero or more
named agents that live in the open folder ("workspace"). This is v1 of a
"server" that will later move out of the app (to a Mac mini, with iOS and
laptop clients), so the runtime is kept separate from the views and from where
it runs.

## Vocabulary

- **Workspace**: the folder open in a window (`workspace?.root` in
  `EditorWindowController`). Agents exist only when a workspace is open
  (directory mode). Single-file windows keep today's generic assistant.
- **Agent profile**: a named persona stored in the workspace.
- **Chat** (`AgentConversation`): a transcript plus its participants. No
  participants means the generic assistant, exactly as today. One participant
  is a chat with that agent. Several is a group chat.
- **Thread**: one participant's private model session inside one chat (its own
  CLI session id / API history). The generic assistant is a thread with no profile.

Existing names to keep: `AgentStore` already means the app-wide conversation
store. The profile store is `AgentRoster`.

## On disk (the workspace is the source of truth)

```
<workspace>/agent-memories/<agent_name>/
    agent.json        {"id": uuid, "name": "Lorekeeper", "tagline": "...", "avatar": "avatar.png", "created": iso8601}
    instructions.md   the description the human wrote; it is the agent's system prompt body
    avatar.png        optional; `avatar` in agent.json may also be a workspace-relative path or an https URL
    MEMORY.md         index of the agent's memories, one line per memory file
    *.md              memories
```

- `<agent_name>` is the display name made filesystem-safe (keep case and
  spaces; strip `/`, `:` and leading dots; unique within the workspace).
- Everything is plain files so agents edit their own profile with their normal
  file tools: rewriting `instructions.md`, `tagline`, or pointing `avatar` at
  an image (path or URL). `AgentRoster` watches the folder and reloads; when
  `avatar` is a URL or a path outside the agent folder it copies the image in
  as `avatar.<ext>` and rewrites the field.
- `tagline` is the one-line role others see. If missing, use the first
  sentence of `instructions.md` (max ~140 chars).
- Chats are app state, not workspace content: JSON files in
  `Application Support/Catalog/Chats/<chat id>.json` (test mode: a temp dir).

## Types (Sources/Catalog/Agent/)

```swift
struct AgentProfile: Identifiable, Equatable, Sendable {
    let id: UUID
    var name: String
    var tagline: String          // resolved (never empty if instructions exist)
    var instructions: String
    var avatarURL: URL?          // local file
    let directory: URL           // <workspace>/agent-memories/<name>
    var memoryIndexURL: URL      // directory/MEMORY.md
}

@MainActor @Observable final class AgentRoster {
    static func roster(for workspace: URL) -> AgentRoster   // one per workspace root, cached
    let workspace: URL
    private(set) var agents: [AgentProfile]                 // sorted by name
    func create(name: String, instructions: String, avatar: NSImage?) throws -> AgentProfile
    func update(_ id: UUID, instructions: String?, tagline: String?, avatar: NSImage?) throws
    func delete(_ id: UUID) throws                          // moves the folder to the Trash
    func memories(of id: UUID) -> [URL]                     // .md files except instructions.md, MEMORY.md first
    func agent(named: String) -> AgentProfile?              // case-insensitive, for @mentions
}

enum AgentPrompt {
    /// The system prompt for `agent` in a chat with `participants`, given everyone in the workspace.
    static func system(for agent: AgentProfile, participants: [AgentProfile], roster: [AgentProfile], workspace: URL) -> String
}
```

`AgentPrompt.system` contains, in order: who you are (name, instructions); your
memory folder and the rule to read `MEMORY.md` before working and to save
memories both when asked and on your own when you learn something durable
about the world, the user's preferences, or your tasks (one fact per file,
indexed in `MEMORY.md`); how to change your own description, tagline or picture
(edit the files above); the roster (name: tagline) of other agents in the
workspace; group chat etiquette (below); then the existing Catalog assistant
instructions (`AgentCLIPrompt.instructions`).

## Runtime

```
AgentConversation
  participants: [UUID]              agent ids, in the order added; the workspace is fixed once the first is added
  workspace: URL?
  items: [Item]                     shared transcript; Item gains `author: UUID?` (nil = human or generic assistant)
  threads: [ThreadKey: AgentThread] ThreadKey = agent id, or .generic
  router logic (below)

AgentThread                         extracted from today's AgentConversation
  the CLI session id / API history, sent-context digests, running Task
  cursor: Int                       how much of the chat's message log it has seen
  inbox: [Ping]                     mentions waiting for it
  isRunning
```

Turns run through a seam so tests (and later a remote host) can replace it:

```swift
protocol AgentTurnRunner: Sendable {
    func run(_ request: AgentTurnRequest, onEvent: @MainActor (AgentStreamEvent) -> Void) async throws
}
// AgentTurnRequest: backend, prompt, systemPrompt, sessionID, directory, extraDirectory, images, mcp
```

The default runner wraps `ClaudeCodeRunner` / `CodexRunner` / the API loop;
they gain a `systemPrompt` parameter (today a constant).

### Routing rules

1. **Human message.** Appended to the transcript. Targets are the agents
   @mentioned in it; with no mention, every participant (or the generic
   thread when there are none). A target that is running is cancelled first
   (the human interrupts), then every target starts a turn. The hop budget
   resets.
2. **An agent's reply is its chat message**, streamed into an item it authors.
   When the turn ends, @mentions of other participants in the reply become
   pings in those agents' inboxes.
3. **Pings never interrupt.** An idle agent with a ping starts a turn. A
   running agent finishes first, then starts a turn for what queued.
4. **Unmentioned messages** are read by everyone on their next turn (via the
   cursor) but wake no one.
5. **Each turn's prompt** is the usual `<context>` block, then the messages
   since the thread's cursor as `Name: text` (the human is "User"), then one
   line saying why the agent is up (the user wrote / @X mentioned you / you
   were interrupted by the user).
6. **Passing.** An agent with nothing useful to add replies with exactly
   `[[pass]]`; that item is hidden (also while it streams) and wakes no one.
7. **Hop budget.** At most 8 agent-triggered turns per human message per chat.
   After that, pings wait unread until the human writes again.
8. Etiquette in the system prompt: reply to the human directly; @mention
   another agent only when the human's objective needs their role; do not
   thank, acknowledge or chat; `[[pass]]` when the message is not for your role.

Agents work in the workspace root with the same tools as today. File conflicts
between agents rely on the CLIs' read-before-edit check; nothing more in v1.
The Apple on-device backend does not support agents.

## UI (AgentPanel)

- **Header.** Left: chat title with chevron; clicking opens the chat list.
  Center: the avatar button. Right: today's buttons.
- **Chat list**: a popover styled like the app (not an NSMenu), like the
  Messages sidebar: "New Session" first, then one row per chat with avatar(s),
  title, last-message preview, relative time, an unread dot, and a spinner
  while any agent in it is working. Right-click a row: Close.
- **Avatar button**: an empty circle with a + when the chat has no agent;
  otherwise the participants' avatars (overlapping when several). Clicking
  opens "Add an agent": the workspace's agents (checkmark on participants;
  clicking toggles), then "Create New…". Right-click an agent: Get Info.
  Hidden when no workspace is open.
- **New Agent modal**: picture (choose or drop an image; default is a
  monogram on a color derived from the name), name, description.
- **Get Info**: avatar, name, tagline, instructions (editable), memory files
  (click opens them in a tab), Show in Finder, Delete.
- **Transcript**: an agent's messages and tool rows carry its avatar and name;
  several agents can stream at once; typing @ in the input completes
  participant names.

## Later (not v1)

A daemon hosting `AgentRoster`, chats and the runner behind an API; clients
(Mac, iOS) subscribing to transcript and file changes; file locks and
per-agent write scopes; scheduled agent work.
