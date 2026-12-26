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
AgentConversation (AgentConversation.swift)
  participants: [UUID]              agent ids, in the order added; the workspace is fixed once the first is added
  workspace: URL?
  items: [Item]                     shared transcript; Item has `author: UUID?` (nil = human or generic assistant)
                                    and `seq: Int?`, its message's number in the chat's log
  generic: AgentThread              the assistant without a profile
  threads: [UUID: AgentThread]      one per agent, kept after it leaves in case it returns
  hops                              agent-triggered turns since the human last wrote
  router logic (below)

AgentThread (AgentThread.swift)     extracted from the old AgentConversation
  the CLI session id / API history, sent-context digests, running Task
  cursor: Int                       how many messages of the chat's log it has read
  inbox: [UUID]                     who has mentioned it (pings)
  pendingHuman, wasInterrupted      a human turn waiting for an interrupted one to end
  isRunning, activeItem             for the UI (spinners, typing indicators)
```

The log is the chat's complete messages in completion order: a human
message, or one agent turn's text (split around its tool rows), numbered when
it completes. A turn cut off by the human is numbered before the message
that cut it off. Old chats without numbers are numbered on load (each user
message, and each run of replies by one author, is one message).

Turns run through a seam so tests (and later a remote host) can replace it:

```swift
protocol AgentTurnRunner: Sendable {
    @MainActor func run(_ request: AgentTurnRequest, onEvent: @MainActor (AgentStreamEvent) -> Void) async throws
}
// AgentTurnRequest: backend, prompt, systemPrompt, sessionID, history (API), directory,
// extraDirectory, images, openFile/openInTab (the API's file tools)
```

`DefaultAgentTurnRunner` wraps `ClaudeCodeRunner` / `CodexRunner` / the API
loop (`ClaudeAPITurn`, which reports its growing history as a `.history`
event), and launches the MCP servers itself, so requests don't carry them.
`AgentStore(runner:)` injects it; a conversation's `runner` overrides it.
The system prompt reaches Claude Code through `--append-system-prompt` and
the API through `system`, every turn. Codex has no flag that survives
`exec resume`, so its thread puts the system prompt in the prompt's
`<context>` block in a new session and again whenever it changes. Agents'
prompts are rebuilt from `AgentPrompt.system(...)` each turn, and agents run
in the chat's workspace whatever the window has open.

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
   After that, pings wait unread until the human writes again; then every
   agent with waiting pings gets a turn (under the new budget), whether or
   not the new message names it.

Details as built: an @mention matches the longest participant name after an
"@" that starts a word (names may have spaces), ignoring case and
diacritics; mentions of oneself, of agents outside the chat, or in a reply
cut off by the human or Stop are ignored. A human message with no
participant mentioned goes to all of them ("The user wrote to everyone in
the chat."); one that names agents, or a chat with one agent, is direct
("The user wrote to you."). A thread's catch-up is capped at the latest 30
messages and ~24k characters, with a line saying how many were omitted.
The generic thread's prompt stays the bare question unless it has missed
messages (agents that have left) or was interrupted. `stop()` cancels every
thread, drops waiting human turns and inboxes, and leaves cursors alone.
Agents deleted from the workspace stay in `participants`, show as "Removed
agent", and are skipped; with no live agents the generic thread answers.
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
- **Transcript**: messages only, laid out like a Messages group chat (see
  "Quiet chat" below); @mentions of agents show bold (in the link color in
  replies). Typing @ in the input lists the
  chat's agents above the field (arrows, Return or Tab, Escape). The
  placeholder says who the message goes to ("Message Lorekeeper…",
  "Message the group…"). Send stays available while agents work, beside Stop.
- **Titles**: a chat with agents is titled with their names until its first
  message, then by that message as before; the header's subtitle lists the
  agents. In the chat list a group shows two avatars overlapping diagonally.
- **Apple Intelligence**: the picker explains it can't run agents; choosing
  it in a chat with agents starts a new chat.
- **Persistence**: `ChatRecord` stays schema 1 with optional additions:
  `participants`, `workspace`, `item.author`, `item.seq`, and per-agent
  threads (keyed by the agent id's uuidString) with `cursor`, `inbox` and
  `interrupted`.

### Quiet chat

Every chat (group, one agent, the generic assistant, the video editor's
panel) shows only messages: the user's, agents' (text, tables, media),
permission cards and quiet failure notes. Tool steps, commands, their
output and narration never show inline; they stay in the data and the saved
chat, and are shown on demand.

- **Layout.** In a chat with agents, an avatar gutter on the left: each run
  of an agent's rows has its name small above the first row and its face
  beside the last (tight spacing within a run, more between speakers). The
  user's messages stay bubbles on the right. Agent text has no bubble (long
  Markdown and tables read better without one).
- **Status row** (`AgentStatusRow`): one per working thread, in its slot after
  the last item (generic first, then agents in the order they joined). The
  agent's face, small typing dots and a dim one-line caption: the name when
  the row starts a run, then the headline with "…" ("Reading Hero.md…"), or
  only the dots until there's something worth saying. Fixed height, no box.
  It appears the moment the user sends; a new headline waits until the last
  has shown 0.8 s, then cross-fades (a plain fade with Reduce Motion). Only
  the dots move, as Core Animation layer animations run by the render
  server, so a working agent costs the main thread nothing (SwiftUI or
  symbol-effect animations redraw on it every frame; no shimmer). While the agent's message streams in, the row
  gives way to it; when the turn ends with nothing to say it fades. "Stopping…"
  until a stopped run has really ended; an interrupted agent keeps its row,
  back to dots. VoiceOver reads it as one sentence ("Lorekeeper is reading
  Hero.md") and announces changes at most every 10 s.
- **Crowd.** Three or more agents working share one row: their faces, the
  dots, and the line of whichever changed most recently (held ≥ 3 s).
- **Headlines** (`AgentHeadline`, pure and tested alone): from a step's tool
  name and input (the `toolCall` stream event; Claude Code's file path or
  description is read from the input while it streams, so "Editing Hero.md…"
  shows before the edit's text has arrived): Claude Code's tools (Bash's
  own `description` when given), Codex's commands (named by program: reading,
  searching, tests, building…), file changes and web searches, the Claude
  API's file tools, Catalog's tools (video editor, handoff, tables and
  spreadsheets, `request_access`), "Server · Tool" for other MCP tools, and a
  humanised name otherwise. No code, no full paths.
- **Details** (`AgentWorkDetails`): clicking a working agent's row (or the
  crowd) opens a popover: face, name, elapsed time, Stop for that agent alone
  (the global Stop stays), what it's doing now, "Steps so far" (one line per
  step; a file step offers Open; each step's exact command or input behind
  its own disclosure) and its latest reasoning when the backend shows any
  (Claude Code's thinking, Codex's reasoning). For a finished turn: click the
  agent's face beside the run, or "Show Work" in a reply's context menu;
  the popover lists the files it changed (with Open) and its steps. There is
  no footer under messages.
- **Narration rule.** All backends' prompts say everything written is posted
  to the chat: work silently, post results, decisions and questions
  (`AgentCLIPrompt.etiquette`). In the transcript, a text segment followed by
  a tool call while under 200 characters is a working note (in the steps,
  never shown): a new segment is held up to 1 s (or until it passes 200
  characters) before it shows, so a note never flashes in and out. Longer
  text streams as a message; a turn may post several; its last segment is
  always a message. The decision is saved on the item (`narration`); older
  chats are decided by the same rule from the saved order. The log and its
  numbering are unchanged: notes are still part of the turn's message.
- **Cards and failures.** A waiting permission card takes its agent's slot
  (its status row hidden); answered cards stay where they were. A failed
  turn is a quiet note, "Lorekeeper couldn't finish: <first line>", with
  Retry while it is the agent's latest word (Retry runs the thread again with
  a note saying the last turn failed).
- **Data.** Items gain optional `turn` (the turn's id), `tool`, `input`
  (JSON, long strings shortened) and `elapsed` (the turn's seconds, once it
  ends), with the same names and types as iOS (`CatalogCore`'s
  `ChatRecord`), and a working note is saved as kind `"note"` (loaded as
  assistant text marked as a note, so the log is unchanged). Mac-only
  extras: `headline` and `narration: false` (text decided to be a message).
  Threads gain `turn` (`AgentTurnStamp`: id and start), `isStopping` and
  `reasoning`.
  `AgentTurnActivity.turns(items)` derives each turn's steps, files and
  timing (older chats: each run of non-user items by one author is a turn),
  and `AgentTranscript.rows(items, live:)` the rows; both are pure.
- **Test hooks.** `--transcript` entries may carry `"tool"`, `"input"`,
  `"narration"`, `"turn": "t1"` (with `"seconds": N` on one of its entries
  for its duration) and a tool `"status"`; a file's `"working": [{"agent"?,
  "headline"?, "steps"?: [entries], "seconds"?, "stopping"?, "reasoning"?}]`
  shows agents (or, without `agent`, the assistant) at work without a model,
  and a running permission entry by a working agent sits in its slot.
  `--chat-details <name|assistant|crowd>` opens that row's details popover
  (snapshots save it as `path-child1.png`). Tests: `Support/QuietChatTests`
  (headlines, words, the rule) and the "Quiet chat" section of
  `Support/WorkspaceTests` (scripted streams, crowd, older chats, saving).

### Select All

Each message is its own text view, so AppKit's ⌘A would stop at one. In the
panel (floating, docked, and the video editor's), `ConversationSelection`
takes ⌘A from the hosting view's key equivalents, before the menus:

- In an input with text, ⌘A selects that text, as in any field.
- In an empty input, or after clicking a message, it selects the whole
  conversation: every message is highlighted. ⌘C copies them as text, each
  under its writer's name, without tool steps or working notes.
- Clicking, typing, Escape, switching chats or moving the panel ends it.
- A click in the panel that lands on no text focuses the input
  (`CatalogWindow.onClick`), so ⌘A doesn't still go to the note.

Edit > Select All chosen with the pointer still acts on the focused text alone.

## Later (not v1)

A daemon hosting `AgentRoster`, chats and the runner behind an API; clients
(Mac, iOS) subscribing to transcript and file changes; file locks and
per-agent write scopes; scheduled agent work.
