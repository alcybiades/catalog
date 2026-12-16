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
- UI: the quiet chat (below): Messages-style runs with avatars, one small
  status indicator per working agent; the composer's placeholder says who
  you're writing to; typing `@` suggests the chat's agents, then (after two
  letters) files in the folder. The avatar button in the bar opens chat
  details: add or remove agents, the model, pin.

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

Files an agent read or changed open from its details sheet (and memory
files from the agent editor) in the **Files** section
(`AppModel.showInFiles`, which switches sections and pushes the file
there). The transcript no longer shows file chips or tool rows.

### Changes and undo

Every write, edit or move an agent makes records a `FileChange` (before and
after text, up to 200 KB) on its step, saved with the chat. The agent's
details sheet lists the files it changed; **Review** opens a line diff with
**Undo This Change**, which only runs while the file is still exactly as
the agent left it (otherwise it says so). This is the phone's counterpart of
the Mac putting an agent's edit to an open note on that note's undo stack.

## Visible permissions

Same vocabulary and saved shape as the Mac (PR #80): a `PermissionAsk`
saved as a `kind: "permission"` item, answered Allow once / Always allow /
Deny (with an optional note the agent receives).

The owner's policy (`AgentPermissionPolicy`, CatalogCore): an agent working
inside the folder the person picked never asks to read, search, create,
edit, move or rename files there, including hidden files and other agents'
folders. **Only deleting a file asks.** Nothing on the phone reaches outside
the folder (`FileScope` refuses it in the tool itself), so there is no other
card.

| Call | Card | "Always" offered |
| --- | --- | --- |
| `delete_file` (to Recently Deleted) | "Delete Budget.csv?" | the file's folder (never the folder's top level) |

The card is calm and compact, in the asking agent's run beside its avatar
(its status indicator hides while it waits): the question, one line on
where the file goes, **Delete** / **Don't Allow**, and a ⋯ menu with
"Always Allow: Changes in notes/", "Don't Allow, with a Note…" and "Show
Request" (the exact JSON). Answered, it shrinks to one dim line ("Delete
Budget.csv · Allowed once").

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

## Quiet chat

Agent chats (group chats, one-agent chats, the generic assistant) show
only messages, like a Messages group chat where bots get on with the work.
The product decision is the quiet-chat spec plus the owner's steer: it
should feel like iMessage.

**Transcript.** The person's messages are bubbles on the right. Each
agent's run of messages sits in left bubbles beside its avatar (at the
run's foot, as in Messages), with its name small above the run in a group.
Tight spacing inside a run, more between authors; insertions spring in
(plain fades under Reduce Motion). Never inline: tool calls, commands,
code the agent ran, tool output, reasoning, file chips, work footers.
Inline: messages, the delete card, quiet failure notes ("Lorekeeper
couldn't finish: Claude is overloaded right now. Try again shortly." with
Retry), and the "interrupted, tap to continue" row.

**Status indicator.** Each working agent has one small indicator in the
slot its next message will land in: a typing bubble with three breathing
dots beside its avatar, and next to it a short dim caption once there is
something worth saying ("Reading Kyoto Trip.md…", "Searching the
folder…"), with a soft shimmer. One line, fixed height, truncated in the
tail; no box, border or card. It shows the moment the person sends (the
turn starts synchronously), hides while the agent streams a message (the
message is the indicator then) or waits on a card, and continues under the
agent's own message without repeating its name. Captions are held at
least 0.8 s (`HeadlineHold`) and cross-fade; the same step gaining its
input refines in place. When the message arrives it takes the indicator's
place in the same run, so the run (name, avatar) stays put and only the
bubble fades in: the run's identity is its turn id, shared by the
indicator and the message. A turn with nothing to say (`[[pass]]`, or only
work) just fades out. Three or more agents working collapse into one crowd
indicator: a small avatar cluster, the dots, "3 agents are working…" over a
line following whoever changed last, each line held at least 3 s
(`CrowdLine`). VoiceOver reads the indicator as one element ("Lorekeeper is
reading Kyoto Trip.md"), and announces changes at most every 10 s
(`AnnouncementThrottle`).

**Details on demand.** Tapping an indicator, or an agent's avatar (or
"Show Work" in the avatar's long-press menu), opens a half-height sheet
(`AgentWorkSheet`, medium and large detents): the avatar, name and a live
m:ss clock with the current caption and **Stop** for that agent only
(`ChatSession.stop(_ thread:)`), or for a finished run a one-line summary
("Edited Hero.md and Notes.md · 48s", `WorkSummary`); **Files changed**
(Review opens the diff with Undo; Open shows the file); and **Steps** (one
checkmarked line per step, newest last, Open for a file it touched, the
exact tool name and input behind a per-step chevron, working notes in
italics). The crowd indicator opens a list of the working agents, each
leading to its sheet. The Messages API backend streams no reasoning, so the
sheet has none.

**What counts as a message** (`NarrationRule`). A text segment is held
(not shown) until it is decided: a segment under 200 characters followed
straight away by a tool call is a working note (`kind: "note"`, saved, in
the steps; other agents never see it in the chat log); a segment that
reaches 200 characters, or has been held 1 s, or ends the turn, is a
message and streams in. A turn may post several messages. The prompts
(`AgentPrompts.host`, every chat) now say: everything you write is posted
to the chat for everyone; work silently, don't announce or narrate steps;
post results, decisions and questions, briefly; name files in italics, no
code unless asked. Group-chat rules (`[[pass]]`, @mention only when
needed) are unchanged.

**Turns and old chats.** Every item a turn produces carries its `turn` id,
and the turn's items get `elapsed` when it ends; tool steps also carry
`tool` and `input` (pretty JSON). All are optional `ChatRecord.Item`
fields. `QuietTranscript.layout` (CatalogCore) decides what shows and
attaches each finished turn's steps to its last message (a turn that said
nothing lends its work to the agent's next message, else its previous one,
so nothing it changed becomes unreachable). Chats saved before turns
existed are grouped by run: an agent's steps since the person last wrote
belong to its next message (messages with the same log number are one
turn), so they load into the new look with their tool rows behind the
avatar. A turn the person interrupts before it said anything keeps its id
(the indicator stays, back to dots), and so does Retry after a failure.

**Stopping.** Stop shows "Stopping…" until the run has ended. On the phone
tools run in process and cancelling ends the stream at once, so this
normally lasts a frame; it matters for a remote transport.

**CatalogCore (`Agent/QuietChat.swift`)**, UI-free so the Mac can adopt
it: `ActivityHeadline` (captions for the phone's tools, Claude Code's and
Codex's, Catalog's Mac tools such as `editor_*`, `open_file` and the
Wikipedia tools, `mcp__server__tool` as "Server · Tool…", humanised
snake_case otherwise; `Bash` uses its own `description` turned into a
participle, else "Running a command…"; `TodoWrite` is thinking: dots),
`NarrationRule`, `HeadlineHold`, `CrowdLine`, `AnnouncementThrottle`,
`QuietTranscript`, `WorkSummary`, `QuietFailure`. Transports report a
call's name and input with `AgentEvent.toolCall` (the API transport sends
it with an empty input when the block starts, then with the parsed input).
Tests: `iOS/Tests/QuietChatTests.swift`.

**Staged scenes** (test mode, with `-fixtures`; `QuietStage`): `-stage
working|flow|two|crowd|continue|card|failure|stopping` adds a third fixture
agent (Cartographer), opens a "Kyoto" chat for the scene, sends its prompt
and answers through a `ScriptedTransport` whose pauses and slow tools
(`.pause`, `.slowTool`) hold each state; `-stage-details <agent>|work|crowd`
opens the details sheet (`work`: the last reply's, once the chat is quiet),
`-stage-large` at the large detent, `-stage-stop <s>` presses Stop;
`-focus-composer` raises the keyboard. For example:

```sh
xcrun simctl launch <udid> app.catalog.ios -test-mode -fixtures -stage crowd -theme dark-glass
```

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
`-agent`, `-chat <n>`) and the `-stub-agent` scenario there, and the quiet
chat's `-stage` scenes above.
