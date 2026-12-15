# Agent permissions: visible approvals and scope

Agents reach the folder they work in (the workspace, or the note's folder)
plus a per-run scratch folder. Safe things stay pre-approved exactly as
before: edits in the working directory (`acceptEdits`), sandboxed scripts
(`AgentScripting`), WebSearch/WebFetch, and Catalog's own tools (tables,
video editor). Anything else becomes a **card in the chat** instead of a
silent denial, and agents can **ask for more** with `request_access`.

## Pieces

| File | What |
|---|---|
| `Agent/AgentPermissionRules.swift` | Pure rules (Foundation only, tested alone): request cards, "Always allow" suggestions, rule matching, shell command analysis, Claude Code's reply JSON, blocked-output detection. |
| `Agent/AgentPermissions.swift` | `AgentPermissionStore` (remembered rules), `AgentPermissionBroker` (waiting cards, Dock badge), `AgentPermissionRun` (one run's MCP endpoint: `approve` + `request_access`), `AgentToolAccess` (Claude API tools), test-mode scripting. |
| `Agent/AgentPermissionViews.swift` | `PermissionCard`, the rules lists (agent Get Info, Settings → Agent Permissions…). |

## Claude Code: `--permission-prompt-tool`

Every Claude Code run gets a permission endpoint on the app's loopback MCP
server (`/mcp/permissions-<uuid>`, 127.0.0.1 only, the per-launch bearer
token in the environment as for the other window tools, so the handler is
only callable with that token) and:

```
--mcp-config {…"catalog-permissions": {"type":"http","url":…,"headers":{"Authorization":"${CATALOG_MCP_n_H0}"}}}
--permission-prompt-tool mcp__catalog-permissions__approve
--allowedTools …,mcp__catalog-permissions__request_access   (not the whole server)
```

Contract, verified against the installed `claude` 2.1.330 with a probe
server and then with the app (see "Verified" below), and matching the docs'
"Permission prompt tool returned an invalid result" entry:

- Request (`tools/call` arguments): `{"tool_name": "Bash", "input": {…the tool's input…}, "tool_use_id": "toolu_…"}`.
- Answer: one text block, no `structuredContent`, holding
  `{"behavior":"allow"}` (no `updatedInput` needed since 2.1.207; we never
  change the input) or `{"behavior":"deny","message":"…"}`. The run
  continues after a deny; the model sees the message (with the user's note).
- `updatedPermissions: [{"type":"addDirectories","directories":[folder],"destination":"session"}]`
  on an allow adds a folder for the rest of the session: later Read, Edit
  and Write there don't ask again (verified: one card, then three file
  operations in that folder ran). It does **not** widen the Bash sandbox
  (verified: a sandboxed `echo > folder/file` still failed "operation not
  permitted" after it).
- The CLI waits for the answer with no timeout of its own: cards never time
  out. Stopping the run (Stop, a new message that interrupts it, closing the
  chat) ends the CLI and answers every card it was waiting on as denied
  ("Stopped").
- The model can see `approve` as a tool. If it calls it, Claude Code asks
  `approve` about itself, and the handler always denies that.

What reaches the handler: commands the sandbox can't auto-approve (compound
or unanalysable ones, e.g. `for f in …; do … > "$f"`; every non-read-only
command when scripting is off), file tools outside the working directories,
MCP tools not pre-approved, and so on. What doesn't: things the sandbox
refuses at run time (a write outside, a host not on the allowlist), which
show up as tool errors; those become **blocked cards** (below).

## Cards

A card shows what (title), the exact command/path/URL/input in a monospaced,
selectable, wrapped box (never shortened; a long one scrolls in its box and
says how many lines), why it needs approval (and the agent's own
`description`), "Show request" for the whole input as JSON, and:

- **Allow once** (for `request_access`: **Allow in Chat**).
- **Always allow**, when a narrow rule exists (the rule is spelled out under
  the buttons).
- **Deny…** with an optional note sent back to the agent.

Cards queue in the transcript in arrival order; each run waits only for its
own. They work wherever `AgentPanel` is (the docked and floating assistant,
the video editor's panel) and in group chats (the card sits in the asking
agent's run, under its name). While a card waits: the chat list shows a
raised hand instead of the spinner, the chat is marked unread if it isn't
on screen, the Dock icon shows the number of waiting cards, and if Catalog
is in the background the Dock icon bounces once (`informationalRequest`).

Answered cards keep their outcome ("Allowed once", "Always allowed: …",
"Denied · “note”", "Stopped") and are saved with the chat (`permission` on
`ChatRecord.Item`).

## "Always allow" rules

Granularity (`PermissionRules.suggestion`):

- **Bash**: a prefix of whole words: the program, or program + subcommand
  for `git`, `npm`, `cargo`, `make`, `docker`, `gh`… (`git status`, not
  `git`). Matching only accepts a single *simple* command: any unquoted
  `; & | < > ( ) $ \` { } * ? [ ] ~ ! #`, newline, a leading `VAR=` or a
  `$`/backtick inside double quotes makes it not match, so
  `git status && rm -rf ~`, `git status; rm …`, `git status | sh`,
  `git status $(…)` all get their own card. No Always is offered for
  compound commands, interpreters and programs that run other programs or
  destroy things (`sh`, `python3`, `node`, `env`, `xargs`, `sudo`, `find`,
  `rm`, `curl`, `ssh`, `osascript`…), or `git -c …`.
- **WebFetch**: the exact host (`example.com` doesn't cover `evil.example.com`
  or `example.com.evil.org`).
- **Files**: the file's folder, read or read-write (symlinks resolved, so a
  link inside can't lead out; `/` and top-level folders are never offered).
- **Other tools** (MCP tools…): the tool by name. Never for Bash, file tools
  or WebFetch.

Rules are stored per **working directory** (the workspace for agents) and
per agent (or `assistant`), in
`Application Support/Catalog/AgentPermissions/<hash>.json` (a temporary
folder in test mode). **Not** in the workspace's `agent-memories/<name>/`
folder, where profiles and memories live, because agents write their own
folders with their normal file tools: an agent could grant itself access.
Never in `~/.claude` or `~/.codex`. They're listed, each with Revoke, in
the agent's Get Info sheet ("Always allowed") and in Settings → Agent
Permissions… (every folder and agent).

Matching is Catalog's: a remembered rule answers `approve` at once (no
card); Claude Code's own rule matcher isn't involved.

## `request_access`

On the same endpoint (Claude Code and Codex reach it over MCP; the Claude
API gets it as an in-process tool): `{path, access: read|read-write}` or
`{domain}`, with a required `reason`. The user answers on the same card
(Allow in Chat / Always Allow / Deny…). The system prompt
(`AgentPrompt.accessInstructions`) tells every run it exists and to ask
rather than work around a denial. A grant "for this chat" lives on the
thread (not saved); "Always" is a remembered rule. When it applies:

| Backend | Folder | Domain |
|---|---|---|
| Claude Code | File tools at once (a read is allowed by the handler; a read-write grant adds the folder for the session via `updatedPermissions`). The sandboxed shell from the next turn (`--add-dir`). | WebFetch already reaches any host. The sandboxed shell from the next turn (`sandbox.network.allowedDomains` in `--settings`). |
| Codex | Next turn: `--add-dir` (fresh) or `sandbox_workspace_write.writable_roots` (resume). | Next turn: `network_access=true` — Codex's sandbox can't allow one host, so this turns the network on for that chat's Codex turns (the card and the tool result say so). |
| Claude API | At once (its file tools check the grant). | Nothing changes: it has no general network tool. |

When a grant only works from the next turn, the tool result tells the
agent to end its turn with one line, and Catalog starts the next turn
automatically with a note saying what was granted (`AgentThread.followUp`,
once per grant).

## Blocked: never silent

`codex exec` can't ask anyone (`approval_policy="never"`; there's no host
callback in `exec` — `codex app-server`/`mcp-server` have approval
requests, a possible later route). Claude Code's sandbox refuses at run
time without asking. So these are detected in the event streams and shown as
**blocked cards** ("Blocked: network access · api.example.com",
"Blocked: writing outside the workspace · /path"), with **Allow & Retry**,
**Always & Retry** and **Dismiss**. Allowing adds the grant and starts the
thread's next turn with a note ("Earlier this was blocked: … The user
allowed it; retry what failed."). Detected (`PermissionRules.blocked`):

- Claude Code Bash tool errors with `<sandbox_violations>` (`deny
  network-outbound host:port`, `deny file-write* /path`) or
  `operation not permitted: /path`.
- `permission_denials` in Claude Code's result that never reached a card
  (rules or modes Claude Code applies itself).
- Codex `command_execution` failures with "operation not permitted",
  "Read-only file system", "Could not resolve host: X", DNS errors with a URL
  in the command; and, since `codex exec --json` doesn't list every command
  it runs (verified: a refused `echo > /outside/file` never appeared as an
  item), "operation not permitted: /path" in its reply text.

## In-process backends

The Claude API's file tools (`AgentTools`) used to refuse any path outside
the working directory; with a run's `AgentToolAccess` they ask on the same
card (read for list/read/search/open, write for write/edit/create/move),
honour remembered folder rules, and refuse on Deny. Apple Intelligence has
no tools.

## Tests

- `make test`: `Support/PermissionTests` (the pure rules: shell analysis,
  prefixes, operator safety, folder/domain/tool matching, symlink escape,
  cards, reply JSON, blocked detection, decoding) and permission cases in
  `Support/WorkspaceTests` (a card the run waits on, deny with note, a
  waiting card denied when the run ends, a blocked card that survives the
  turn and retries with the grant, Claude API tools asking, saved cards,
  CLI arguments).
- `make test-permission-mcp`: the real app in test mode, driven with curl as
  Claude Code drives it (`Support/PermissionMCPTest`), with a scripted
  approver through `<info>.cmd` (`allow`, `always`, `deny [note]`, `state`):
  token required, exact card text, allow/deny/always, a remembered
  `git status` not covering `git status && rm -rf ~/Documents`, two queued
  requests, `request_access` then a write in that folder allowed with
  `addDirectories`, the handler refusing itself, and the command lines.
- Test flags: `--permission-auto allow|always|deny` (test mode) answers every
  card 0.4 s after it shows; `--permission-mcp-info <file>` writes a
  permission endpoint for the current chat and the `claude`/`codex`
  arguments a run would use. `.build/tests/permission-mcp-test --serve N
  [--auto allow|deny]` keeps an instance up for a real `claude` run from
  the shell with those arguments.
- Card snapshots without a model: `--transcript
  Support/PermissionMCPTest/cards.json --assistant-docked --snapshot
  path.png` (entries with `"role": "permission"`, a `"permission"` object
  and `"status": "running"|"done"|"failed"`).

## Verified with real CLIs (from the shell, read-only use of the signed-in CLI)

- Claude Code 2.1.330, haiku, with exactly the arguments the test-mode app
  wrote (`--serve` with `--auto allow`): an unanalysable `for … > "$f.txt"`
  loop came to the handler, was allowed, ran and created the files; the
  agent called `request_access` for a folder outside (card, allowed), then
  read a file there with no further card. With `--auto deny`: the loop and
  an outside Read were denied with the note, nothing was written, and the
  model reported the denials; `curl https://example.com` failed in the
  sandbox with `deny network-outbound example.com:443`, which is the output
  the blocked-card detector is tested on.
- Codex 0.164.0 (`codex exec --json`, workspace-write, network off): the
  DNS failure and the unlisted refused write described above.

Not verified end to end: a blocked card and its retry from a real CLI run
inside the app (the test HOME has no CLI sign-in, so app-launched runs
can't reach a model; the stream parsing is covered by the detector tests
on recorded output, and the retry by the scripted-runner tests); the Dock
badge and bounce (test-mode instances have no Dock icon).
