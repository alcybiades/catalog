# Catalog for iPhone: agents

Talk to any agent in the picked folder, several at once, have them edit
files and hand work to each other, from the phone. Builds on the foundation
in `docs/ios.md`; the Mac's model is `docs/multi-agent.md` and (permission
cards) `docs/agent-permissions.md` from PR #80.

## Group chats and handoffs

`ChatSession` (app) is a port of the Mac's `AgentConversation` routing, with
the pure parts in CatalogCore (`AgentRouting.swift`: `AgentMentions`,
`AgentTurnPrompt`, `ChatLog`):

- A chat has `participants` (agent ids, in the order added) and one
  `ChatThread` per agent plus the generic one; each keeps its own Messages
  API history, `cursor` into the chat's numbered log, `inbox` of pings and
  `pendingHuman`. Saved as `ChatRecord.threads[<uuid>]`, exactly the Mac's
  shape, so a chat file opens on either side.
- The user's message goes to the agents it @mentions, else to all of them
  (or the generic assistant when there are none). A target still replying
  is cut off and restarted with "The user interrupted your previous reply."
- **Handoff = a mention in an agent's reply.** When a turn ends, the agents
  it @mentions get a ping and start a turn (never interrupting a busy one).
  Their prompt is the messages since their cursor as `Name: text` plus
  "@Lorekeeper mentioned you.", so the work and its context arrive in the
  same transcript, and the answer comes back the same way: the helper
  mentions the requester, who picks it up. At most 8 agent-triggered turns
  per user message (`hopBudget`); waiting pings run when the user writes
  again. `[[pass]]` replies are hidden and wake no one.
- Each agent's turn uses its own system prompt (`AgentPrompts.system`, the
  Mac's sections: role, memory, profile, team, etiquette), its own model
  (`agent.json` `model`, else the chat's), and its own folder as
  `agentFolder` (which it may change without asking).
- UI: in a group each run of an agent's messages carries its avatar and
  name; several typing indicators can show at once; the composer's
  placeholder says who you're writing to; typing `@` suggests the chat's
  agents, then (after two letters) files in the folder. The avatar button
  opens chat details: add or remove agents, the model, pin.

## Agent profiles

`AgentProfiles` (CatalogCore) reads and now writes
`<folder>/agent-memories/<name>/` in the Mac's format, through
`NSFileCoordinator`: `agent.json` pretty-printed with sorted keys and a
trailing newline (unknown keys kept), `instructions.md` trimmed plus one
newline, the starter `MEMORY.md`, a square PNG `avatar.png` of at most 512
px. Names are sanitized and checked for collisions exactly as the Mac does
(and, as on the Mac, set once; agents keep `id` and `name`). Deleting moves
the folder to Recently Deleted.

The phone adds one optional key, `"model": "claude-…"`. The Mac ignores it
and keeps it when it rewrites `agent.json`.

Agents list: chat list → ⋯ → Agents in This Folder. The editor has picture
(Photos), name, tagline, instructions, model, the memory files (tapping one
opens it in Files), the folder's "Always allowed" rules for that agent
(Revoke), and Delete. Memory itself is the agent's job, as on the Mac: its
system prompt tells it to read `MEMORY.md` first and save one fact per file
with its ordinary file tools. The roster is reread when the Agents section
appears, on pull to refresh, and whenever the app becomes active, so an
agent made on the Mac shows up after iCloud syncs it.

## Attachments

The composer's + menu: Photos (`PhotosPicker`, up to 6), Camera (hidden
where there's none, e.g. the simulator), From This Folder… (a searchable
picker), Files… (document picker). Typing `@` also offers folder files.

- Photos and images from outside the folder are downscaled (longest side
  2048 px, JPEG) into the app's `Attachments/` folder, so the transcript
  shows them after relaunch; Claude gets them as image blocks, downscaled
  again to 1568 px (`AgentImage`, as the tools do).
- PDFs go as document blocks (before the text, as the API recommends);
  small UTF-8 files from outside the folder go inline in an `<attachment>`
  tag; folder files are named in the message ("(Attached: notes/a.md)")
  for the agent to read with its tools.
- A thread is sent each message's attachments once: an agent that joins
  later or is pinged gets the ones it hasn't seen.
- Saved as `ChatRecord.Item.media` (`image`, `pdf`, `document`, `file`).

Files a reply names (in backticks or emphasis) that exist in the folder
show as chips under it; those, tool rows and memory files open in the
**Files** section (`AppModel.showInFiles`, which switches sections and
pushes the file there).

### Changes and undo

Every write, edit or move an agent makes records a `FileChange` (before and
after text, up to 200 KB) on its tool row, saved with the chat. The chip
("+3 −1 · Review or undo", "New file · 5 lines …") opens a line diff with
**Undo This Change**, which only runs while the file is still exactly as
the agent left it (otherwise it says so). This is the phone's counterpart of
the Mac putting an agent's edit to an open note on that note's undo stack.

## Visible permissions

Same vocabulary and saved shape as the Mac (PR #80): a `PermissionAsk`
card in the transcript, in the asking agent's run, with the exact path,
why, "Show request", and **Allow Once / Always Allow / Deny…** (with an
optional note the agent receives). Answered cards keep their outcome
("Allowed once", "Always allowed: Changes in notes/", "Denied · “…”",
"Stopped") and are saved as `kind: "permission"` items.

What asks (`AgentPermissionPolicy`, CatalogCore), everything else in the
folder staying pre-approved:

| Call | Card | "Always" offered |
| --- | --- | --- |
| `delete_file` (new tool; to Recently Deleted) | Delete a file | the file's folder (never the folder's top level) |
| `move_file` | Rename a file / Move a file | the folder, for renames within it |
| write, edit or create in another agent's `agent-memories/<name>/` (or any agent folder, for the generic assistant) | Change another agent's files | that agent's folder |
| write, edit or create under a hidden path (`.obsidian/…`) | Change a hidden file | the file's folder |

There is no web tool on the phone, so nothing network-related asks. The gate
is in `AgentFileTools.run`, so every transport (and the scripted one) goes
through it; with no approver a risky call fails with a message to the
model, never silently. Cards never time out; Stop, a new message to that
agent, or iOS suspending the turn answers them as "Stopped". While a card
waits the chat list shows a raised hand, and if the chat isn't on screen it
is marked unread (and notifies, in the background).

"Always" rules are per folder and per agent in the app's Application
Support (`AgentPermissions/<hash>.json`), never in the folder (agents write
their own folders, so they could grant themselves access). Folder rules are
stored relative to the picked folder.

## Staying alive

`BackgroundTurns` and `TurnLifecycle` (pure, tested):

- Leaving the app with a turn running takes a background task assertion
  (`beginBackgroundTask`, about 30 s) and releases it as soon as nothing is
  responding.
- If time runs out first, running turns are cut off cleanly: partial
  replies are kept and numbered, unfinished tool calls get "Stopped"
  results in the history (so the next request is valid), and the thread is
  marked `suspended` (saved). A connection lost while backgrounded counts
  the same. The chat then shows "Lorekeeper was interrupted — tap to
  continue"; continuing starts a turn whose prompt says the previous reply
  was cut off and to carry on without repeating itself. A new message to
  that agent supersedes it; × dismisses it.
- A reply (or a card) in a chat that isn't on screen marks it unread; in the
  background it also posts a local notification (tapping opens the chat)
  and sets the badge. Notification permission is asked the first time the
  user sends a message, not at launch.
- Not built: a Live Activity, and `BGContinuedProcessingTask` for turns
  longer than the background time (a possible next step: it needs a
  user-visible progress UI).

## Chat list

Pinned first, then newest. Search (titles, agent names, message text), pin
and mark read on the leading swipe, rename and delete on the trailing swipe
(and the context menu), "Recent" or "By Agent" grouping (⋯ menu; group
chats under "Groups"), empty and no-results states, and an "Add your Claude
API key" banner while there's none. Groups show two overlapping avatars;
monograms use the Mac's palette and initials.

Errors in a chat say what happened and offer what helps: no or rejected key
→ Open Settings; offline, connection lost, rate limited, overloaded (and
"stopped after many steps") → **Retry**, which reruns that thread's turn
from the history it started with (the API rejects two user messages in a
row, so nothing is appended twice; the transport also merges a new prompt
into a trailing user message left by a turn stopped before Claude answered).

## Transport seam

`AgentTransport` is unchanged in shape (`run(request) -> stream of events`);
the request gained who is speaking (`agentID`, `agentName`, `agentFolder`),
`attachments`, `approve` (an async approver closure) and `rules`, and the
events `toolChange`. Routing stays in the chat, so a transport only ever
runs one participant's turn. A remote Mac agent or a cloud (MCP/API) agent
would conform the same way: run the turn wherever it runs, stream the same
events, forward approval asks through `approve`, and send `history` only if
it keeps a Messages API history (a remote one may keep its session
server-side). Neither is built.

## Models

Default `claude-opus-5-5`; Settings, chat details and the agent editor offer
`claude-sonnet-5-5`, `claude-haiku-5-5`, `claude-fable-5-2`. The API client
(`ClaudeMessages`) is unchanged: adaptive thinking, streaming, eager tool
input, server-side refusal fallback where the model has it. Image and
document block shapes were checked against the current API docs.
**Live API calls are unverified**: there was no key; everything above runs
against `ScriptedTransport` and recorded streams.

## Test flags

See the table in `docs/ios.md` (`-send`, `-draft`, `-attach`, `-agents`,
`-agent`, `-chat <n>`) and the `-stub-agent` scenario there.
